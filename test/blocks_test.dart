import 'dart:async';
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
import 'package:messenger/crypto/signal_store.dart';
import 'package:uuid/uuid.dart';

import 'support/signal_party.dart';

const _uuid = Uuid();

ApiClient _apiFor(String userId, String deviceId, MockClient client) =>
    ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: client,
      onTokens: (_) async {},
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(days: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: userId,
        deviceId: deviceId,
      ));

Map<String, dynamic> _directEnvelope({
  required String envelopeId,
  required Party sender,
  required Uint8List ciphertext,
  String? acceptedAt,
}) =>
    {
      'envelope_id': envelopeId,
      'kind': 'direct',
      'sender_user_id': sender.userId,
      'sender_device_id': sender.deviceId,
      'message_id': _uuid.v4(),
      'version': EnvelopeFormat.version,
      'ciphertext': base64Encode(ciphertext),
      'accepted_at': acceptedAt ?? '2026-12-25T10:00:00Z',
    };

Map<String, dynamic> _groupMessageEnvelope({
  required String envelopeId,
  required String groupId,
  required int groupVersion,
  required Party sender,
  required Uint8List ciphertext,
  String? acceptedAt,
}) =>
    {
      'envelope_id': envelopeId,
      'kind': 'group_message',
      'group_id': groupId,
      'group_version': groupVersion,
      'sender_user_id': sender.userId,
      'sender_device_id': sender.deviceId,
      'message_id': _uuid.v4(),
      'version': EnvelopeFormat.version,
      'ciphertext': base64Encode(ciphertext),
      'accepted_at': acceptedAt ?? '2026-12-25T10:00:00Z',
    };

Map<String, dynamic> _groupSnapshot(
  String groupId,
  Party owner,
  List<Party> members, {
  int version = 1,
  String myRole = 'member',
}) =>
    {
      'group_id': groupId,
      'version': version,
      'owner_id': owner.userId,
      'closed': false,
      'my_role': myRole,
      'my_joined_version': 0,
      'members': [
        for (final m in members)
          {
            'user_id': m.userId,
            'display_name': m.userId,
            'role': m.userId == owner.userId ? 'owner' : 'member',
            'joined_version': 0,
            'devices': [
              {
                'device_id': m.deviceId,
                'identity_key': base64Encode(m.keys.identityPublicKey),
              }
            ],
          }
      ],
    };

Future<Uint8List> _encryptDirect(
    Party from, Party to, Uint8List payload) async {
  if (await from.repo.contact(to.userId) == null) {
    await from.addContact(to);
  }
  return from.store.unit((u) async {
    if (!await u.hasSession(to.deviceId)) {
      await u.processPreKeyBundle(to.deviceId, to.bundle());
    }
    final ct = await u.encrypt(to.deviceId, payload);
    return ct.toEnvelope();
  });
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('blocks_test');
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  test(
      'blocked user messages in direct and group chats are hidden, '
      'counters and chat order unchanged, ACK sent, group rename still applied',
      () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final carol = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    await alice.init();
    await bob.init();
    await carol.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
      await carol.close();
    });

    await alice.addContact(bob);
    await alice.addContact(carol);
    await bob.addContact(alice);

    final groupId = _uuid.v4();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
          w,
          _groupSnapshot(groupId, bob, [bob, alice], version: 1),
          name: 'Original Group',
        ));

    final inbox = <Map<String, dynamic>>[];
    final acked = <String>[];
    final serverBlocks = <Map<String, dynamic>>[];

    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            return http.Response(jsonEncode({'blocks': serverBlocks}), 200);
          }
          if (req.method == 'PUT' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            final row = {
              'user_id': bob.userId,
              'display_name': 'Bob',
              'blocked_at': '2026-12-25T09:00:00Z',
            };
            serverBlocks
              ..removeWhere((b) => b['user_id'] == bob.userId)
              ..add(row);
            return http.Response(jsonEncode(row), 200);
          }
          if (req.method == 'GET' && req.url.path == '/v1/inbox') {
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
            final ids =
                (jsonDecode(req.body)['envelope_ids'] as List).cast<String>();
            acked.addAll(ids);
            return http.Response(jsonEncode({'acked': ids.length}), 200);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);

    await mAlice.syncBlocks();

    // Establish initial messages: Bob first, then Carol (so Carol is on top).
    final beforeMsgId = _uuid.v4();
    inbox.add(_directEnvelope(
      envelopeId: 'env-before-bob',
      sender: bob,
      ciphertext: await _encryptDirect(
        bob,
        alice,
        PayloadCodec.text(beforeMsgId, 'before block', DateTime.utc(2026, 12, 25, 9)),
      ),
    ));
    expect(await mAlice.fetchInbox(), 1);

    final carolMsgId = _uuid.v4();
    inbox.add(_directEnvelope(
      envelopeId: 'env-carol',
      sender: carol,
      ciphertext: await _encryptDirect(
        carol,
        alice,
        PayloadCodec.text(carolMsgId, 'hi from carol', DateTime.utc(2026, 12, 25, 9, 1)),
      ),
    ));
    expect(await mAlice.fetchInbox(), 1);

    final orderBefore = (await alice.repo.chats()).map((c) => c.id).toList();
    final bobSummaryBefore =
        (await alice.repo.chat(Conversation.directId(bob.userId)))!;
    final groupSummaryBefore =
        (await alice.repo.chat(Conversation.groupConversationId(groupId)))!;

    // Alice blocks Bob.
    await mAlice.blockUser(bob.userId);
    expect(await alice.repo.isBlocked(alice.repo.db, bob.userId), isTrue);

    // Bob creates a sender key, sends SKDM + direct text + direct unsupported +
    // group text + group rename (Bob is owner!).
    final distId = _uuid.v4();
    final skdm = await bob.store
        .unit((u) => u.createSenderKeyDistribution(distId));
    final skdmCt = await _encryptDirect(
      bob,
      alice,
      PayloadCodec.skdm(groupId, distId, skdm),
    );
    final blockedDirectCt = await _encryptDirect(
      bob,
      alice,
      PayloadCodec.text(_uuid.v4(), 'hidden direct', DateTime.utc(2026, 12, 25, 10)),
    );
    final blockedUnsupportedCt = await _encryptDirect(
      bob,
      alice,
      utf8.encode(jsonEncode({'v': 99, 'type': 'future_thing', 'id': _uuid.v4()})),
    );
    final groupTextCt = await bob.store.unit((u) => u.encryptGroup(
        distId,
        PayloadCodec.groupText(
            _uuid.v4(), 'hidden group msg', DateTime.utc(2026, 12, 25, 10, 1))));
    final groupRenameCt = await bob.store.unit((u) => u.encryptGroup(
        distId,
        PayloadCodec.rename(
            _uuid.v4(), 'Renamed By Blocked Owner', DateTime.utc(2026, 12, 25, 10, 2))));

    inbox.addAll([
      _directEnvelope(envelopeId: 'env-skdm', sender: bob, ciphertext: skdmCt),
      _directEnvelope(
          envelopeId: 'env-blocked-direct',
          sender: bob,
          ciphertext: blockedDirectCt),
      _directEnvelope(
          envelopeId: 'env-blocked-unsup',
          sender: bob,
          ciphertext: blockedUnsupportedCt),
      _groupMessageEnvelope(
        envelopeId: 'env-blocked-grp-text',
        groupId: groupId,
        groupVersion: 1,
        sender: bob,
        ciphertext: groupTextCt,
      ),
      _groupMessageEnvelope(
        envelopeId: 'env-blocked-grp-rename',
        groupId: groupId,
        groupVersion: 1,
        sender: bob,
        ciphertext: groupRenameCt,
      ),
    ]);

    acked.clear();
    expect(await mAlice.fetchInbox(), 0);
    // All 5 envelopes were ACKed.
    expect(
      acked,
      containsAll([
        'env-skdm',
        'env-blocked-direct',
        'env-blocked-unsup',
        'env-blocked-grp-text',
        'env-blocked-grp-rename',
      ]),
    );

    // Direct chat with Bob: only the pre-block message exists; unread count &
    // last message unchanged.
    final bobMsgs = await alice.repo.messages(Conversation.directId(bob.userId));
    expect(bobMsgs.map((m) => m.id).toList(), [beforeMsgId]);
    final bobSummaryAfter =
        (await alice.repo.chat(Conversation.directId(bob.userId)))!;
    expect(bobSummaryAfter.conversation.unreadCount,
        bobSummaryBefore.conversation.unreadCount);
    expect(bobSummaryAfter.last?.id, bobSummaryBefore.last?.id);
    expect(bobSummaryAfter.isBlocked, isTrue);

    // Direct chat order between Carol and Bob did not change (Carol still above Bob).
    final orderAfter = (await alice.repo.chats()).map((c) => c.id).toList();
    expect(
      orderAfter.indexOf(Conversation.directId(carol.userId)),
      lessThan(orderAfter.indexOf(Conversation.directId(bob.userId))),
    );
    expect(
      orderBefore.indexOf(Conversation.directId(carol.userId)),
      lessThan(orderBefore.indexOf(Conversation.directId(bob.userId))),
    );

    // Group: blocked text was NOT saved, unread unchanged, but rename WAS applied!
    final grpMsgs =
        await alice.repo.messages(Conversation.groupConversationId(groupId));
    expect(grpMsgs.where((m) => m.body == 'hidden group msg'), isEmpty);
    final grpInfo = (await alice.repo.group(groupId))!;
    expect(grpInfo.name, 'Renamed By Blocked Owner');
    final groupSummaryAfter =
        (await alice.repo.chat(Conversation.groupConversationId(groupId)))!;
    expect(groupSummaryAfter.conversation.unreadCount,
        groupSummaryBefore.conversation.unreadCount);
  });

  test(
      'SKDM from blocked user is processed so their new group message '
      'decrypts after unblock', () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    await alice.init();
    await bob.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
    });

    final groupId = _uuid.v4();
    // Bob is a NON-CONTACT group member!
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
          w,
          _groupSnapshot(groupId, alice, [alice, bob],
              version: 1, myRole: 'owner'),
          name: 'Shared Group',
        ));

    final inbox = <Map<String, dynamic>>[];
    final serverBlocks = <Map<String, dynamic>>[];

    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            return http.Response(jsonEncode({'blocks': serverBlocks}), 200);
          }
          if (req.method == 'PUT' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            final row = {
              'user_id': bob.userId,
              'display_name': 'Bob From Server',
              'blocked_at': '2026-12-25T09:00:00Z',
            };
            serverBlocks
              ..clear()
              ..add(row);
            return http.Response(jsonEncode(row), 200);
          }
          if (req.method == 'DELETE' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            serverBlocks.clear();
            return http.Response('', 204);
          }
          if (req.method == 'GET' && req.url.path == '/v1/group-invites') {
            return http.Response('{"invites":[]}', 200);
          }
          if (req.method == 'GET' && req.url.path == '/v1/inbox') {
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
            return http.Response('{"acked":1}', 200);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);

    await mAlice.syncBlocks();
    // Block non-contact group member Bob.
    await mAlice.blockUser(bob.userId);
    final blockedList = await alice.repo.blockedUsers();
    expect(blockedList.single.userId, bob.userId);
    expect(blockedList.single.displayName, 'Bob From Server');

    // While blocked, Bob sends SKDM and a group message.
    final distId = _uuid.v4();
    final skdm = await bob.store
        .unit((u) => u.createSenderKeyDistribution(distId));
    final skdmCt = await _encryptDirect(
      bob,
      alice,
      PayloadCodec.skdm(groupId, distId, skdm),
    );
    final hiddenGroupCt = await bob.store.unit((u) => u.encryptGroup(
        distId,
        PayloadCodec.groupText(
            _uuid.v4(), 'sent while blocked', DateTime.utc(2026, 12, 25, 10))));
    inbox.addAll([
      _directEnvelope(envelopeId: 'env-skdm', sender: bob, ciphertext: skdmCt),
      _groupMessageEnvelope(
        envelopeId: 'env-hidden',
        groupId: groupId,
        groupVersion: 1,
        sender: bob,
        ciphertext: hiddenGroupCt,
      ),
    ]);
    expect(await mAlice.fetchInbox(), 0);

    // Alice unblocks Bob. The message sent during block still does NOT appear.
    await mAlice.unblockUser(bob.userId);
    expect(await alice.repo.blockedUsers(), isEmpty);
    final msgsBefore =
        await alice.repo.messages(Conversation.groupConversationId(groupId));
    expect(msgsBefore.where((m) => m.body == 'sent while blocked'), isEmpty);

    // Bob sends a NEW group message using the SAME sender key (no new SKDM):
    // Alice decrypts it because she processed the SKDM while Bob was blocked!
    final afterId = _uuid.v4();
    final afterCt = await bob.store.unit((u) => u.encryptGroup(
        distId,
        PayloadCodec.groupText(
            afterId, 'after unblock', DateTime.utc(2026, 12, 25, 10, 5))));
    inbox.add(_groupMessageEnvelope(
      envelopeId: 'env-after',
      groupId: groupId,
      groupVersion: 1,
      sender: bob,
      ciphertext: afterCt,
    ));
    expect(await mAlice.fetchInbox(), 1);
    final got = await alice.repo.message(afterId);
    expect(got?.body, 'after unblock');
  });

  test(
      'deferred envelope, pending group message waiting for key, and '
      'undecryptable message from blocked user are not shown', () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bobNewKeyDir = await Directory('${tmp.path}/bob_new_key_1').create();
    final bobNewKey = Party(bob.userId, bob.deviceId, bobNewKeyDir.path);
    await alice.init();
    await bob.init();
    await bobNewKey.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
      await bobNewKey.close();
    });

    await alice.addContact(bob);
    final groupId = _uuid.v4();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
          w,
          _groupSnapshot(groupId, alice, [alice, bob],
              version: 1, myRole: 'owner'),
          name: 'Group',
        ));

    final inbox = <Map<String, dynamic>>[];
    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            return http.Response(
              jsonEncode({
                'blocks': [
                  {
                    'user_id': bob.userId,
                    'display_name': 'Bob',
                    'blocked_at': '2026-12-25T09:00:00Z',
                  }
                ]
              }),
              200,
            );
          }
          if (req.method == 'GET' && req.url.path == '/v1/inbox') {
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
            return http.Response('{"acked":1}', 200);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);
    await mAlice.syncBlocks();

    // 1. PreKey message from Bob under a new unconfirmed key (would normally
    //    be deferred in deferred_envelopes + markKeyMismatch).
    final deferCt = await _encryptDirect(
      bobNewKey,
      alice,
      PayloadCodec.text(_uuid.v4(), 'new key msg', DateTime.utc(2026, 12, 25, 10)),
    );
    // 2. Corrupt direct envelope (would normally be undecryptable).
    final corruptCt = Uint8List.fromList([SignalStore.whisperType, 1, 2, 3, 4]);
    // 3. Group message without SKDM (would normally be parked in
    //    group_pending_messages).
    final distId = _uuid.v4();
    await bob.store.unit((u) => u.createSenderKeyDistribution(distId));
    final pendingGrpCt = await bob.store.unit((u) => u.encryptGroup(
        distId,
        PayloadCodec.groupText(
            _uuid.v4(), 'waiting for key', DateTime.utc(2026, 12, 25, 10))));
    // 4. Corrupt group message (would normally be group undecryptable).
    final corruptGrpCt = Uint8List.fromList([9, 9, 9]);

    inbox.addAll([
      _directEnvelope(envelopeId: 'env-defer', sender: bob, ciphertext: deferCt),
      _directEnvelope(
          envelopeId: 'env-corrupt', sender: bob, ciphertext: corruptCt),
      _groupMessageEnvelope(
        envelopeId: 'env-grp-pending',
        groupId: groupId,
        groupVersion: 1,
        sender: bob,
        ciphertext: pendingGrpCt,
      ),
      _groupMessageEnvelope(
        envelopeId: 'env-grp-corrupt',
        groupId: groupId,
        groupVersion: 1,
        sender: bob,
        ciphertext: corruptGrpCt,
      ),
    ]);

    expect(await mAlice.fetchInbox(), 0);
    expect(await alice.repo.messages(Conversation.directId(bob.userId)), isEmpty);
    // Deferred envelope from blocked contact under an unconfirmed key is kept
    // with `receivedWhileBlocked: true` so an SKDM inside is not lost, while
    // staying invisible (`deferredCount == 0`, no chat rows, unread == 0).
    final kept = await alice.repo.deferredFor(alice.repo.db, bob.userId);
    expect(kept.length, 1);
    expect(kept.single.receivedWhileBlocked, isTrue);
    final bobChat = (await alice.repo.chat(Conversation.directId(bob.userId)))!;
    expect(bobChat.deferredCount, 0);
    expect(bobChat.conversation.unreadCount, 0);
    expect(bobChat.last, isNull);
    expect((await alice.repo.contact(bob.userId))!.keyChanged, isTrue);
    expect(
      await alice.repo.messages(Conversation.groupConversationId(groupId)),
      isEmpty,
    );
    expect(await alice.repo.allPendingGroupMessages(), isEmpty);
  });

  test('block during incoming processing and stale GET /v1/blocks response',
      () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    await alice.init();
    await bob.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
    });
    await alice.addContact(bob);

    final syncGate = Completer<void>();
    final syncStarted = Completer<void>();
    var firstBlocksGet = true;

    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            if (firstBlocksGet) {
              firstBlocksGet = false;
              return http.Response('{"blocks":[]}', 200);
            }
            if (!syncStarted.isCompleted) syncStarted.complete();
            await syncGate.future;
            // Stale server snapshot from before Bob was blocked!
            return http.Response('{"blocks":[]}', 200);
          }
          if (req.method == 'PUT' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'blocked_at': '2026-12-25T09:00:00Z',
              }),
              200,
            );
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);

    // Initial sync completes so DB is synced.
    await mAlice.syncBlocks();

    // Start a second sync that stalls in flight.
    final staleSync = mAlice.syncBlocks();
    await syncStarted.future;

    // While GET /v1/blocks is in flight, Alice blocks Bob.
    await mAlice.blockUser(bob.userId);
    expect(await alice.repo.isBlocked(alice.repo.db, bob.userId), isTrue);

    // Now the stale GET /v1/blocks (without Bob) returns: must NOT undo block!
    syncGate.complete();
    await staleSync;
    expect(await alice.repo.isBlocked(alice.repo.db, bob.userId), isTrue);

    // Also test blocking mid-incoming (beforeDefer hook):
    final newKeyDir = await Directory('${tmp.path}/bob_new_key').create();
    final bobNewKey = Party(bob.userId, bob.deviceId, newKeyDir.path);
    await bobNewKey.init();
    addTearDown(bobNewKey.close);
    await alice.repo.removeBlockedUser(bob.userId);
    mAlice.incoming.beforeDefer = () async {
      await alice.repo.upsertBlockedUser(BlockedUser(
        userId: bob.userId,
        displayName: 'Bob',
        blockedAt: DateTime.utc(2026, 12, 25, 10),
      ));
    };
    final ct = await _encryptDirect(
      bobNewKey,
      alice,
      PayloadCodec.text(_uuid.v4(), 'race defer', DateTime.utc(2026, 12, 25, 10)),
    );
    final changes = ChatChanges();
    final visible = await mAlice.incoming.handle(
      _directEnvelope(envelopeId: 'env-race', sender: bob, ciphertext: ct),
      changes,
    );
    expect(visible, isFalse);
    // Deferred with receivedWhileBlocked = true (invisible in deferredCount and
    // dropped without a trace if opened after confirmation).
    final raceKept = await alice.repo.deferredFor(alice.repo.db, bob.userId);
    expect(raceKept.length, 1);
    expect(raceKept.single.receivedWhileBlocked, isTrue);
    expect(
      (await alice.repo.chat(Conversation.directId(bob.userId)))!.deferredCount,
      0,
    );
    expect(await alice.repo.messages(Conversation.directId(bob.userId)), isEmpty);
  });

  test(
      'fresh DB blocks inbox until GET /v1/blocks succeeds; '
      'already-synced DB works offline with saved list', () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    await alice.init();
    await bob.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
    });
    await alice.addContact(bob);

    var failBlocks = true;
    var inboxCalls = 0;
    final inbox = <Map<String, dynamic>>[
      _directEnvelope(
        envelopeId: 'env-1',
        sender: bob,
        ciphertext: await _encryptDirect(
          bob,
          alice,
          PayloadCodec.text(_uuid.v4(), 'hi', DateTime.utc(2026, 12, 25, 10)),
        ),
      ),
    ];

    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            if (failBlocks) throw http.ClientException('offline');
            return http.Response(
              jsonEncode({
                'blocks': [
                  {
                    'user_id': bob.userId,
                    'display_name': 'Bob',
                    'blocked_at': '2026-12-25T09:00:00Z',
                  }
                ]
              }),
              200,
            );
          }
          if (req.method == 'GET' && req.url.path == '/v1/inbox') {
            inboxCalls++;
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
            return http.Response('{"acked":1}', 200);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);

    // Fresh DB + GET /v1/blocks fails: inbox MUST NOT be fetched!
    expect(await mAlice.fetchInbox(), 0);
    expect(inboxCalls, 0);
    expect(await alice.repo.hasBlocksSynced(), isFalse);

    // Now GET /v1/blocks succeeds (Bob is blocked): inbox runs and hides Bob's msg.
    failBlocks = false;
    expect(await mAlice.fetchInbox(), 0);
    expect(inboxCalls, 1);
    expect(await alice.repo.hasBlocksSynced(), isTrue);
    expect(await alice.repo.messages(Conversation.directId(bob.userId)), isEmpty);

    // Now GET /v1/blocks fails again, but DB already has the synced list:
    // fetchInbox still runs using the saved list!
    failBlocks = true;
    expect(await mAlice.fetchInbox(), 0);
    expect(inboxCalls, 2);
  });

  test('read receipts are not sent while blocked or after unblocking',
      () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    await alice.init();
    await bob.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
    });
    await alice.addContact(bob);

    final sentEnvelopes = <Map<String, dynamic>>[];
    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            return http.Response('{"blocks":[]}', 200);
          }
          if (req.method == 'PUT' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'blocked_at': '2026-12-25T09:00:00Z',
              }),
              200,
            );
          }
          if (req.method == 'DELETE' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            return http.Response('', 204);
          }
          if (req.method == 'GET' && req.url.path == '/v1/group-invites') {
            return http.Response('{"invites":[]}', 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/keys/claim') {
            return http.Response(jsonEncode(bob.claimResponse()), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/envelopes') {
            sentEnvelopes.add(jsonDecode(req.body) as Map<String, dynamic>);
            return http.Response(
              jsonEncode({
                'message_id': _uuid.v4(),
                'accepted_at': '2026-12-25T10:00:00Z',
                'envelopes': [],
              }),
              200,
            );
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);

    // Insert an unread message from Bob received BEFORE block.
    final msgId = _uuid.v4();
    await alice.repo.write((w) async {
      final convId = await alice.repo.ensureDirect(w, bob.userId);
      await alice.repo.insertIncoming(
        w,
        ChatMessage(
          id: msgId,
          conversationId: convId,
          senderUserId: bob.userId,
          outgoing: false,
          body: 'unread before block',
          sentAt: DateTime.utc(2026, 12, 25, 9),
          status: MessageStatus.received,
        ),
      );
    });

    // Block Bob, then open/read the chat.
    await mAlice.blockUser(bob.userId);
    await mAlice.markRead(bob.userId);
    await mAlice.flushOutbox();

    // Marked read locally, but NO read receipt queued or sent!
    expect((await alice.repo.message(msgId))!.readAt, isNotNull);
    expect(await alice.repo.outbox(), isEmpty);
    expect(sentEnvelopes, isEmpty);

    // Unblock Bob and call markRead again: STILL no read receipt for that msg!
    await mAlice.unblockUser(bob.userId);
    await mAlice.markRead(bob.userId);
    await mAlice.flushOutbox();
    expect(await alice.repo.outbox(), isEmpty);
    expect(sentEnvelopes, isEmpty);
  });

  test(
      'group invites from blocked user are hidden locally and reappear after '
      'unblock via GET /v1/group-invites; account_deleted removes block',
      () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    await alice.init();
    await bob.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
    });
    await alice.addContact(bob);

    final inviteId = _uuid.v4();
    final groupId = _uuid.v4();
    var bobBlockedOnServer = false;
    var inviteFetches = 0;
    final inbox = <Map<String, dynamic>>[];

    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            return http.Response('{"blocks":[]}', 200);
          }
          if (req.method == 'PUT' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            bobBlockedOnServer = true;
            return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'blocked_at': '2026-12-25T09:00:00Z',
              }),
              200,
            );
          }
          if (req.method == 'DELETE' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            bobBlockedOnServer = false;
            return http.Response('', 204);
          }
          if (req.method == 'GET' && req.url.path == '/v1/group-invites') {
            inviteFetches++;
            final invites = bobBlockedOnServer
                ? <Map<String, dynamic>>[]
                : [
                    {
                      'invite_id': inviteId,
                      'group_id': groupId,
                      'inviter_id': bob.userId,
                      'inviter_name': 'Bob',
                      'status': 'pending',
                      'created_at': '2026-12-25T09:00:00Z',
                    }
                  ];
            return http.Response(jsonEncode({'invites': invites}), 200);
          }
          if (req.method == 'GET' && req.url.path == '/v1/inbox') {
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
            return http.Response('{"acked":1}', 200);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);

    await mAlice.syncBlocks();
    await mAlice.syncGroupInvites();
    expect((await alice.repo.pendingGroupInvites()).length, 1);

    // Block Bob: invite immediately hidden locally AND stays hidden after sync.
    await mAlice.blockUser(bob.userId);
    expect(await alice.repo.pendingGroupInvites(), isEmpty);
    await mAlice.syncGroupInvites();
    expect(await alice.repo.pendingGroupInvites(), isEmpty);

    // Unblock Bob: unblock automatically re-fetches GET /v1/group-invites and
    // the invite reappears!
    final fetchesBeforeUnblock = inviteFetches;
    await mAlice.unblockUser(bob.userId);
    expect(inviteFetches, greaterThan(fetchesBeforeUnblock));
    final restored = await alice.repo.pendingGroupInvites();
    expect(restored.single.inviteId, inviteId);

    // Re-block Bob, then Bob deletes his account -> removed from blocked_users.
    await mAlice.blockUser(bob.userId);
    expect(await alice.repo.isBlocked(alice.repo.db, bob.userId), isTrue);
    inbox.add({
      'envelope_id': 'env-del',
      'kind': 'account_deleted',
      'sender_user_id': bob.userId,
      'sender_device_id': bob.deviceId,
      'message_id': _uuid.v4(),
      'version': 0,
      'ciphertext': '',
      'account_deleted': {'user_id': bob.userId},
      'accepted_at': '2026-12-25T11:00:00Z',
    });
    await mAlice.fetchInbox();
    expect(await alice.repo.isBlocked(alice.repo.db, bob.userId), isFalse);
    expect((await alice.repo.contact(bob.userId))!.isDeleted, isTrue);
  });

  test(
      'blocked contact replaces phone, sends SKDM + group msg; after unblock '
      'and key confirm, new group msg decrypts while blocked-period msg stays hidden',
      () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bobOld = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bobNewDir = await Directory('${tmp.path}/bob_new_phone').create();
    final bobNew = Party(bobOld.userId, _uuid.v4(), bobNewDir.path);
    await alice.init();
    await bobOld.init();
    await bobNew.init();
    addTearDown(() async {
      await alice.close();
      await bobOld.close();
      await bobNew.close();
    });

    await alice.addContact(bobOld);
    final groupId = _uuid.v4();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
          w,
          _groupSnapshot(groupId, alice, [alice, bobOld],
              version: 1, myRole: 'owner'),
          name: 'Shared',
        ));

    final inbox = <Map<String, dynamic>>[];
    var bobReplaced = false;

    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            return http.Response('{"blocks":[]}', 200);
          }
          if (req.method == 'PUT' &&
              req.url.path == '/v1/blocks/${bobOld.userId}') {
            return http.Response(
              jsonEncode({
                'user_id': bobOld.userId,
                'display_name': 'Bob',
                'blocked_at': '2026-12-25T09:00:00Z',
              }),
              200,
            );
          }
          if (req.method == 'DELETE' &&
              req.url.path == '/v1/blocks/${bobOld.userId}') {
            return http.Response('', 204);
          }
          if (req.method == 'GET' && req.url.path == '/v1/group-invites') {
            return http.Response('{"invites":[]}', 200);
          }
          if (req.method == 'GET' &&
              req.url.path == '/v1/contacts/${bobOld.userId}') {
            final active = bobReplaced ? bobNew : bobOld;
            return http.Response(
              jsonEncode({
                'user_id': active.userId,
                'display_name': 'Bob',
                'since': '2026-12-01T00:00:00Z',
                'devices': [
                  {
                    'device_id': active.deviceId,
                    'identity_key': base64Encode(active.keys.identityPublicKey),
                  }
                ],
              }),
              200,
            );
          }
          if (req.method == 'GET' &&
              req.url.path == '/v1/groups/$groupId/state') {
            final active = bobReplaced ? bobNew : bobOld;
            return http.Response(
              jsonEncode({
                'group': _groupSnapshot(groupId, alice, [alice, active],
                    version: 2, myRole: 'owner'),
                'events': [
                  {
                    'version': 2,
                    'kind': 'member_device_changed',
                    'actor_user_id': active.userId,
                    'target_user_id': active.userId,
                  }
                ],
                'has_more': false,
              }),
              200,
            );
          }
          if (req.method == 'GET' && req.url.path == '/v1/inbox') {
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
            return http.Response('{"acked":1}', 200);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);

    await mAlice.syncBlocks();
    await mAlice.blockUser(bobOld.userId);

    // Bob replaces his phone, creates a sender key, sends SKDM + group message.
    bobReplaced = true;
    final distId = _uuid.v4();
    final skdm = await bobNew.store
        .unit((u) => u.createSenderKeyDistribution(distId));
    final skdmCt = await _encryptDirect(
      bobNew,
      alice,
      PayloadCodec.skdm(groupId, distId, skdm),
    );
    final blockedGrpCt = await bobNew.store.unit((u) => u.encryptGroup(
        distId,
        PayloadCodec.groupText(
            _uuid.v4(), 'sent while blocked', DateTime.utc(2026, 12, 25, 10))));

    inbox.addAll([
      {
        'envelope_id': 'env-dev-chg',
        'kind': 'group_event',
        'group_id': groupId,
        'group_version': 2,
        'sender_user_id': bobNew.userId,
        'sender_device_id': bobNew.deviceId,
        'message_id': _uuid.v4(),
        'version': 0,
        'ciphertext': '',
        'event': {
          'kind': 'member_device_changed',
          'actor_user_id': bobNew.userId,
          'target_user_id': bobNew.userId,
        },
        'accepted_at': '2026-12-25T09:59:00Z',
      },
      _directEnvelope(
          envelopeId: 'env-new-skdm', sender: bobNew, ciphertext: skdmCt),
      _groupMessageEnvelope(
        envelopeId: 'env-blocked-grp',
        groupId: groupId,
        groupVersion: 2,
        sender: bobNew,
        ciphertext: blockedGrpCt,
      ),
    ]);

    expect(await mAlice.fetchInbox(), 0);
    // Deferred SKDM kept silently; blocked group msg dropped; deferredCount == 0.
    expect(
      (await alice.repo.chat(Conversation.directId(bobOld.userId)))!
          .deferredCount,
      0,
    );
    expect(await alice.repo.allPendingGroupMessages(), isEmpty);

    // Alice unblocks Bob: key-change banner state is present, deferredCount still 0.
    await mAlice.unblockUser(bobOld.userId);
    final unblockedBob = (await alice.repo.contact(bobOld.userId))!;
    expect(unblockedBob.keyChanged, isTrue);
    expect(
      (await alice.repo.chat(Conversation.directId(bobOld.userId)))!
          .deferredCount,
      0,
    );

    // Alice confirms Bob's new key: deferred SKDM opens and is processed!
    expect(
      await mAlice.confirmKeyChange(bobOld.userId, seen: unblockedBob),
      isTrue,
    );
    await mAlice.trustWorkDone;
    expect(await alice.repo.deferredFor(alice.repo.db, bobOld.userId), isEmpty);

    // Bob's new group message (no new SKDM) decrypts cleanly; blocked one never appears.
    final afterId = _uuid.v4();
    final afterCt = await bobNew.store.unit((u) => u.encryptGroup(
        distId,
        PayloadCodec.groupText(
            afterId, 'after unblock', DateTime.utc(2026, 12, 25, 10, 5))));
    inbox.add(_groupMessageEnvelope(
      envelopeId: 'env-after-grp',
      groupId: groupId,
      groupVersion: 2,
      sender: bobNew,
      ciphertext: afterCt,
    ));
    expect(await mAlice.fetchInbox(), 1);
    expect((await alice.repo.message(afterId))?.body, 'after unblock');
    final grpMsgs =
        await alice.repo.messages(Conversation.groupConversationId(groupId));
    expect(grpMsgs.where((m) => m.body == 'sent while blocked'), isEmpty);
  });

  test(
      'blocked contact changes key on same device (even when server reports '
      'old key): key banner appears on unblock, SKDM works after confirm, '
      'direct text stays hidden', () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bobReKeyDir = await Directory('${tmp.path}/bob_same_dev_rekey').create();
    final bobReKey = Party(bob.userId, bob.deviceId, bobReKeyDir.path);
    await alice.init();
    await bob.init();
    await bobReKey.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
      await bobReKey.close();
    });

    await alice.addContact(bob);
    final groupId = _uuid.v4();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
          w,
          _groupSnapshot(groupId, alice, [alice, bob],
              version: 1, myRole: 'owner'),
          name: 'SameDevGroup',
        ));

    final inbox = <Map<String, dynamic>>[];
    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            return http.Response('{"blocks":[]}', 200);
          }
          if (req.method == 'PUT' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'blocked_at': '2026-12-25T09:00:00Z',
              }),
              200,
            );
          }
          if (req.method == 'DELETE' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            return http.Response('', 204);
          }
          if (req.method == 'GET' && req.url.path == '/v1/group-invites') {
            return http.Response('{"invites":[]}', 200);
          }
          if (req.method == 'GET' &&
              req.url.path == '/v1/contacts/${bob.userId}') {
            // Server still reports Bob's OLD key for the same device!
            return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'since': '2026-12-01T00:00:00Z',
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                  }
                ],
              }),
              200,
            );
          }
          if (req.method == 'GET' && req.url.path == '/v1/inbox') {
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
            return http.Response('{"acked":1}', 200);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);

    await mAlice.syncBlocks();
    await mAlice.blockUser(bob.userId);

    // Same device, new identity key: sends direct text AND SKDM.
    final distId = _uuid.v4();
    final skdm = await bobReKey.store
        .unit((u) => u.createSenderKeyDistribution(distId));
    final textCt = await _encryptDirect(
      bobReKey,
      alice,
      PayloadCodec.text(_uuid.v4(), 'hidden text under new key',
          DateTime.utc(2026, 12, 25, 10)),
    );
    final skdmCt = await _encryptDirect(
      bobReKey,
      alice,
      PayloadCodec.skdm(groupId, distId, skdm),
    );
    inbox.addAll([
      _directEnvelope(
          envelopeId: 'env-rekey-text', sender: bobReKey, ciphertext: textCt),
      _directEnvelope(
          envelopeId: 'env-rekey-skdm', sender: bobReKey, ciphertext: skdmCt),
    ]);
    expect(await mAlice.fetchInbox(), 0);

    // Even if contact refresh runs and server reports the OLD key, the kept
    // deferred envelope keeps the key-change question pending.
    await mAlice.refreshContact(bob.userId);
    await mAlice.unblockUser(bob.userId);
    final afterUnblock = (await alice.repo.contact(bob.userId))!;
    expect(afterUnblock.keyChanged, isTrue);
    final chatBefore =
        (await alice.repo.chat(Conversation.directId(bob.userId)))!;
    expect(chatBefore.deferredCount, 0);
    expect(chatBefore.conversation.unreadCount, 0);

    // Confirm key: SKDM processed, direct text dropped without a trace!
    expect(
      await mAlice.confirmKeyChange(bob.userId, seen: afterUnblock),
      isTrue,
    );
    await mAlice.trustWorkDone;
    expect(await alice.repo.messages(Conversation.directId(bob.userId)), isEmpty);
    final chatAfter =
        (await alice.repo.chat(Conversation.directId(bob.userId)))!;
    expect(chatAfter.conversation.unreadCount, 0);
    expect(chatAfter.last, isNull);

    // Bob's new group message decrypts using the SKDM from the deferred envelope.
    final grpId = _uuid.v4();
    final grpCt = await bobReKey.store.unit((u) => u.encryptGroup(
        distId,
        PayloadCodec.groupText(
            grpId, 'rekeyed group ok', DateTime.utc(2026, 12, 25, 10, 5))));
    inbox.add(_groupMessageEnvelope(
      envelopeId: 'env-rekey-grp',
      groupId: groupId,
      groupVersion: 1,
      sender: bobReKey,
      ciphertext: grpCt,
    ));
    expect(await mAlice.fetchInbox(), 1);
    expect((await alice.repo.message(grpId))?.body, 'rekeyed group ok');
  });

  test(
      'key confirmed while still blocked: SKDM is processed and direct text '
      'is dropped; new group message decrypts after unblock', () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bobNewDir = await Directory('${tmp.path}/bob_confirm_blocked').create();
    final bobNew = Party(bob.userId, bob.deviceId, bobNewDir.path);
    await alice.init();
    await bob.init();
    await bobNew.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
      await bobNew.close();
    });

    await alice.addContact(bob);
    final groupId = _uuid.v4();
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
          w,
          _groupSnapshot(groupId, alice, [alice, bob],
              version: 1, myRole: 'owner'),
          name: 'ConfirmWhileBlocked',
        ));

    final inbox = <Map<String, dynamic>>[];
    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            return http.Response('{"blocks":[]}', 200);
          }
          if (req.method == 'PUT' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'blocked_at': '2026-12-25T09:00:00Z',
              }),
              200,
            );
          }
          if (req.method == 'DELETE' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            return http.Response('', 204);
          }
          if (req.method == 'GET' && req.url.path == '/v1/group-invites') {
            return http.Response('{"invites":[]}', 200);
          }
          if (req.method == 'GET' && req.url.path == '/v1/inbox') {
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
            return http.Response('{"acked":1}', 200);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
    );
    addTearDown(mAlice.dispose);

    await mAlice.syncBlocks();
    await mAlice.blockUser(bob.userId);

    final distId = _uuid.v4();
    final skdm = await bobNew.store
        .unit((u) => u.createSenderKeyDistribution(distId));
    inbox.addAll([
      _directEnvelope(
        envelopeId: 'env-cb-text',
        sender: bobNew,
        ciphertext: await _encryptDirect(
          bobNew,
          alice,
          PayloadCodec.text(_uuid.v4(), 'blocked direct',
              DateTime.utc(2026, 12, 25, 10)),
        ),
      ),
      _directEnvelope(
        envelopeId: 'env-cb-skdm',
        sender: bobNew,
        ciphertext: await _encryptDirect(
          bobNew,
          alice,
          PayloadCodec.skdm(groupId, distId, skdm),
        ),
      ),
    ]);
    expect(await mAlice.fetchInbox(), 0);

    // Confirm key BEFORE unblocking Bob!
    final seen = (await alice.repo.contact(bob.userId))!;
    expect(seen.keyChanged, isTrue);
    expect(await mAlice.confirmKeyChange(bob.userId, seen: seen), isTrue);
    await mAlice.trustWorkDone;

    // Deferred envelopes drained immediately: SKDM stored, text dropped!
    expect(await alice.repo.deferredFor(alice.repo.db, bob.userId), isEmpty);
    expect(await alice.repo.messages(Conversation.directId(bob.userId)), isEmpty);

    // Unblock Bob and receive a new group message -> decrypts!
    await mAlice.unblockUser(bob.userId);
    final msgId = _uuid.v4();
    inbox.add(_groupMessageEnvelope(
      envelopeId: 'env-cb-grp',
      groupId: groupId,
      groupVersion: 1,
      sender: bobNew,
      ciphertext: await bobNew.store.unit((u) => u.encryptGroup(
          distId,
          PayloadCodec.groupText(
              msgId, 'works after early confirm', DateTime.utc(2026, 12, 25, 10, 5)))),
    ));
    expect(await mAlice.fetchInbox(), 1);
    expect((await alice.repo.message(msgId))?.body, 'works after early confirm');
  });

  test(
      'blocked deferred envelope: rejected key and expired envelope leave no '
      'undecryptable trace in chat', () async {
    final alice = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bob = Party(_uuid.v4(), _uuid.v4(), tmp.path);
    final bobNewDir = await Directory('${tmp.path}/bob_rej_exp').create();
    final bobNew = Party(bob.userId, bob.deviceId, bobNewDir.path);
    await alice.init();
    await bob.init();
    await bobNew.init();
    addTearDown(() async {
      await alice.close();
      await bob.close();
      await bobNew.close();
    });

    await alice.addContact(bob);

    var now = DateTime.utc(2026, 12, 25, 10);
    final repoWithClock = ChatRepository(alice.db.db, clock: () => now);
    addTearDown(repoWithClock.dispose);

    final inbox = <Map<String, dynamic>>[];
    final mAlice = Messenger(
      api: _apiFor(
        alice.userId,
        alice.deviceId,
        MockClient((req) async {
          if (req.method == 'GET' && req.url.path == '/v1/blocks') {
            return http.Response('{"blocks":[]}', 200);
          }
          if (req.method == 'PUT' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'blocked_at': '2026-12-25T09:00:00Z',
              }),
              200,
            );
          }
          if (req.method == 'DELETE' &&
              req.url.path == '/v1/blocks/${bob.userId}') {
            return http.Response('', 204);
          }
          if (req.method == 'GET' && req.url.path == '/v1/group-invites') {
            return http.Response('{"invites":[]}', 200);
          }
          if (req.method == 'GET' &&
              req.url.path == '/v1/contacts/${bob.userId}') {
            return http.Response(
              jsonEncode({
                'user_id': bob.userId,
                'display_name': 'Bob',
                'since': '2026-12-01T00:00:00Z',
                'devices': [
                  {
                    'device_id': bob.deviceId,
                    'identity_key': base64Encode(bob.keys.identityPublicKey),
                  }
                ],
              }),
              200,
            );
          }
          if (req.method == 'GET' && req.url.path == '/v1/inbox') {
            final batch = List<Map<String, dynamic>>.from(inbox);
            inbox.clear();
            return http.Response(
                jsonEncode({'envelopes': batch, 'has_more': false}), 200);
          }
          if (req.method == 'POST' && req.url.path == '/v1/inbox/ack') {
            return http.Response('{"acked":1}', 200);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
      ),
      repo: repoWithClock,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
      clock: () => now,
    );
    addTearDown(mAlice.dispose);

    await mAlice.syncBlocks();
    await mAlice.blockUser(bob.userId);

    // 1. Reject key after unblock: deferred envelope disappears without undecryptable row.
    inbox.add(_directEnvelope(
      envelopeId: 'env-reject',
      sender: bobNew,
      ciphertext: await _encryptDirect(
        bobNew,
        alice,
        PayloadCodec.text(_uuid.v4(), 'to reject', now),
      ),
    ));
    expect(await mAlice.fetchInbox(), 0);
    await mAlice.unblockUser(bob.userId);
    final seenReject = (await repoWithClock.contact(bob.userId))!;
    expect(seenReject.keyChanged, isTrue);
    expect(await mAlice.rejectKeyChange(bob.userId, seen: seenReject), isTrue);
    expect(await repoWithClock.deferredFor(repoWithClock.db, bob.userId), isEmpty);
    expect(
      await repoWithClock.messages(Conversation.directId(bob.userId)),
      isEmpty,
    );

    // 2. Expire deferred envelope after unblock: disappears without undecryptable row.
    final bobNewDir2 = await Directory('${tmp.path}/bob_rej_exp_2').create();
    final bobNew2 = Party(bob.userId, bob.deviceId, bobNewDir2.path);
    await bobNew2.init();
    addTearDown(bobNew2.close);

    await mAlice.blockUser(bob.userId);
    inbox.add(_directEnvelope(
      envelopeId: 'env-expire',
      sender: bobNew2,
      ciphertext: await _encryptDirect(
        bobNew2,
        alice,
        PayloadCodec.text(_uuid.v4(), 'to expire', now),
      ),
    ));
    expect(await mAlice.fetchInbox(), 0);
    await mAlice.unblockUser(bob.userId);
    // Advance clock past keptEnvelopeMaxAge (30+ days) and fetchInbox -> drainDeferred expires it.
    now = now.add(SignalStore.keptEnvelopeMaxAge + const Duration(days: 1));
    expect(await mAlice.fetchInbox(), 0);
    expect(await repoWithClock.deferredFor(repoWithClock.db, bob.userId), isEmpty);
    expect(
      await repoWithClock.messages(Conversation.directId(bob.userId)),
      isEmpty,
    );
  });
}
