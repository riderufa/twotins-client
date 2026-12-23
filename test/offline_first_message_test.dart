import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';

import 'support/signal_party.dart';

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status);

http.Response _err(String code, int status) =>
    _json({'error': {'code': code, 'message': code}}, status);

void main() {
  group('1:1 offline first message to new contact', () {
    late Directory tmp;
    late Party alice, bob, bob2;
    late bool offline;
    late bool bobMoved;
    late bool bobHasPqKeys;
    late String? claimError;
    late int claims;
    late List<Map<String, dynamic>> sent;
    late Messenger m;

    ApiClient buildApi() => ApiClient(
          baseUrl: 'https://api.example.test',
          onTokens: (_) async {},
          httpClient: MockClient((req) async {
            if (offline) throw const SocketException('offline');
            switch (req.url.path) {
              case '/v1/keys/claim':
                claims++;
                if (claimError != null) return _err(claimError!, 403);
                final d = bobMoved ? bob2 : bob;
                return _json(d.claimResponse(pq: bobHasPqKeys));
              case '/v1/contacts/bob':
                final d = bobMoved ? bob2 : bob;
                return _json({
                  'user_id': 'bob',
                  'display_name': 'Bob',
                  'since': DateTime.now().toUtc().toIso8601String(),
                  'devices': [
                    {
                      'device_id': d.deviceId,
                      'identity_key': base64Encode(d.keys.identityPublicKey),
                    },
                  ],
                });
              case '/v1/envelopes':
                final body = jsonDecode(req.body) as Map<String, dynamic>;
                sent.add(body);
                return _json({
                  'message_id': 'msg-${sent.length}',
                  'accepted_at': DateTime.now().toUtc().toIso8601String(),
                  'status': 'accepted',
                  'envelopes': [],
                }, 201);
            }
            return _err('not_found', 404);
          }),
        )..restore(SessionTokens(
            accessToken: 'tok',
            accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
            refreshToken: 'ref',
            refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
            userId: 'alice',
            deviceId: 'dev-alice',
          ));

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('offline_first_msg_test');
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
      offline = false;
      bobMoved = false;
      bobHasPqKeys = true;
      claimError = null;
      claims = 0;
      sent = [];
      m = Messenger(
        api: buildApi(),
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

    Future<List<String>> bobReads() async => [
          for (final e in sent)
            (jsonDecode(await bob.decryptFrom(
                alice,
                base64Decode(((e['messages'] as List).single
                    as Map)['ciphertext'] as String))) as Map)['body'] as String,
        ];

    test('offline -> queued as pending -> online -> claimed, encrypted and '
        'sent in strict order', () async {
      expect(await alice.store.hasSession(bob.deviceId), isFalse);

      offline = true;
      final id1 = await m.sendText('bob', 'first');
      final id2 = await m.sendText('bob', 'second');
      await m.flushOutbox();

      expect(await status(id1), MessageStatus.pending);
      expect(await status(id2), MessageStatus.pending);
      expect(await alice.repo.outbox(), isEmpty);
      expect(await alice.store.hasSession(bob.deviceId), isFalse);
      expect(m.outbox.retryScheduled, isTrue);

      offline = false;
      await m.flushOutbox();

      expect(await status(id1), MessageStatus.sent);
      expect(await status(id2), MessageStatus.sent);
      expect(await alice.repo.outbox(), isEmpty);
      expect(await alice.store.hasSession(bob.deviceId), isTrue);
      expect(claims, 1); // claimed once for first, reused session for second
      expect(await bobReads(), ['first', 'second']);
    });

    test('restart between queueing offline and sending preserves messages '
        'without duplication', () async {
      offline = true;
      final id1 = await m.sendText('bob', 'before-restart-1');
      final id2 = await m.sendText('bob', 'before-restart-2');
      await m.flushOutbox();
      expect(await status(id1), MessageStatus.pending);
      expect(await status(id2), MessageStatus.pending);

      // Simulate app restart: dispose Messenger and reopen DB + SignalStore
      // from the same directory and secure store.
      m.dispose();
      await alice.close();
      await alice.open();
      m = Messenger(
        api: buildApi(),
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
      );

      // Back online on startup: flushOutbox prepares and sends both once.
      offline = false;
      await m.flushOutbox();
      await m.flushOutbox(); // idempotent: no duplicates

      expect(await status(id1), MessageStatus.sent);
      expect(await status(id2), MessageStatus.sent);
      expect(sent, hasLength(2));
      expect(await bobReads(), ['before-restart-1', 'before-restart-2']);
    });

    test('contact key changed before online -> held as blocked, not sent',
        () async {
      offline = true;
      final id1 = await m.sendText('bob', 'one');
      final id2 = await m.sendText('bob', 'two');
      await m.flushOutbox();
      expect(await status(id1), MessageStatus.pending);
      expect(await status(id2), MessageStatus.pending);

      // Bob replaced his phone while Alice was offline.
      bobMoved = true;
      offline = false;
      await m.flushOutbox();

      expect(await status(id1), MessageStatus.blocked);
      expect(await status(id2), MessageStatus.blocked);
      expect(sent, isEmpty);
      expect((await alice.repo.contact('bob'))!.keyChanged, isTrue);
      // No infinite retry loop on blocked messages.
      final claimsAfter = claims;
      await m.flushOutbox();
      expect(claims, claimsAfter);
    });

    test('permanent error on claim (not_a_contact) -> failed, no infinite retry',
        () async {
      offline = true;
      final id1 = await m.sendText('bob', 'one');
      final id2 = await m.sendText('bob', 'two');
      await m.flushOutbox();

      claimError = 'not_a_contact';
      offline = false;
      await m.flushOutbox();

      expect(await status(id1), MessageStatus.failed);
      expect(await status(id2), MessageStatus.failed);
      expect(sent, isEmpty);
      final claimsAfter = claims;
      await m.flushOutbox();
      expect(claims, claimsAfter);
    });

    test('no PQ keys on claim -> noPqKeys, no infinite retry', () async {
      offline = true;
      final id1 = await m.sendText('bob', 'one');
      final id2 = await m.sendText('bob', 'two');
      await m.flushOutbox();

      bobHasPqKeys = false;
      offline = false;
      await m.flushOutbox();

      expect(await status(id1), MessageStatus.noPqKeys);
      expect(await status(id2), MessageStatus.noPqKeys);
      expect(sent, isEmpty);
      final claimsAfter = claims;
      await m.flushOutbox();
      expect(claims, claimsAfter);
    });

    test('client_update_required on claim keeps pending without failing or '
        'scheduling retries', () async {
      offline = true;
      final id1 = await m.sendText('bob', 'wait-for-update');
      await m.flushOutbox();
      expect(await status(id1), MessageStatus.pending);

      claimError = 'client_update_required';
      offline = false;
      await m.flushOutbox();

      expect(await status(id1), MessageStatus.pending);
      expect(sent, isEmpty);
    });
  });

  group('group offline first message when member has no 1:1 session', () {
    late Directory tmp;
    late Party alice, bob;
    late bool offline;
    late List<Map<String, dynamic>> sentDirect;
    late List<Map<String, dynamic>> sentGroup;
    late Messenger m;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('offline_group_msg_test');
      alice = Party('alice', 'dev-alice', tmp.path);
      bob = Party('bob', 'dev-bob', tmp.path);
      await alice.init();
      await bob.init();
      await alice.addContact(bob);
      await bob.addContact(alice);
      offline = false;
      sentDirect = [];
      sentGroup = [];

      // Seed an active group g1 with alice (owner) and bob (member).
      await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
            w,
            {
              'group_id': 'g1',
              'version': 1,
              'owner_id': 'alice',
              'closed': false,
              'my_role': 'owner',
              'my_joined_version': 0,
              'members': [
                {
                  'user_id': 'alice',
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
                  'user_id': 'bob',
                  'display_name': 'Bob',
                  'role': 'member',
                  'joined_version': 1,
                  'devices': [
                    {
                      'device_id': bob.deviceId,
                      'identity_key': base64Encode(bob.keys.identityPublicKey),
                    }
                  ],
                },
              ],
            },
            name: 'Team',
          ));

      final api = ApiClient(
        baseUrl: 'https://api.example.test',
        onTokens: (_) async {},
        httpClient: MockClient((req) async {
          if (offline) throw const SocketException('offline');
          switch (req.url.path) {
            case '/v1/keys/claim':
              return _json(bob.claimResponse());
            case '/v1/envelopes':
              sentDirect.add(jsonDecode(req.body) as Map<String, dynamic>);
              return _json({
                'message_id': 'skdm-${sentDirect.length}',
                'accepted_at': DateTime.now().toUtc().toIso8601String(),
                'status': 'accepted',
                'envelopes': [],
              }, 201);
            case '/v1/groups/g1/messages':
              sentGroup.add(jsonDecode(req.body) as Map<String, dynamic>);
              return _json({
                'message_id': 'gmsg-${sentGroup.length}',
                'accepted_at': DateTime.now().toUtc().toIso8601String(),
                'undelivered_user_ids': [],
              }, 201);
          }
          return _err('not_found', 404);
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
      await tmp.delete(recursive: true);
    });

    test('offline -> queued as pending -> online -> SKDM + group messages '
        'sent in order', () async {
      offline = true;
      final id1 = await m.sendGroupText('g1', 'hello group 1');
      final id2 = await m.sendGroupText('g1', 'hello group 2');
      await m.flushOutbox();

      expect((await alice.repo.message(id1))!.status, MessageStatus.pending);
      expect((await alice.repo.message(id2))!.status, MessageStatus.pending);
      expect(await alice.repo.outbox(), isEmpty);
      expect(sentDirect, isEmpty);
      expect(sentGroup, isEmpty);

      offline = false;
      await m.flushOutbox();

      expect((await alice.repo.message(id1))!.status, MessageStatus.sent);
      expect((await alice.repo.message(id2))!.status, MessageStatus.sent);
      expect(sentDirect, hasLength(1)); // SKDM sent once to bob
      expect(sentGroup, hasLength(2));

      // Bob processes the SKDM and decrypts both group messages in order.
      final skdmEnv =
          (sentDirect.single['messages'] as List).single as Map<String, dynamic>;
      final skdmJson = jsonDecode(await bob.decryptFrom(
          alice, base64Decode(skdmEnv['ciphertext'] as String))) as Map;
      expect(skdmJson['type'], 'skdm');
      final distId = skdmJson['distribution_id'] as String;
      final skdmBytes = base64Decode(skdmJson['skdm'] as String);
      await bob.store.unit<void>(
        (u) => u.processSenderKeyDistribution(
            alice.deviceId, distId, Uint8List.fromList(skdmBytes)),
      );

      final bodies = <String>[];
      for (final g in sentGroup) {
        final ct = base64Decode(g['ciphertext'] as String);
        final plain = await bob.store.unit<Uint8List>(
            (u) => u.decryptGroup(alice.deviceId, distId, ct));
        bodies.add((jsonDecode(utf8.decode(plain)) as Map)['body'] as String);
      }
      expect(bodies, ['hello group 1', 'hello group 2']);
    });
  });

  group('F-33 review regressions & isolation', () {
    late Directory tmp;
    late Party alice, bob, carol;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('f33_regressions_test');
      alice = Party('alice', 'dev-alice', tmp.path);
      bob = Party('bob', 'dev-bob', tmp.path);
      carol = Party('carol', 'dev-carol', tmp.path);
      await alice.init();
      await bob.init();
      await carol.init();
      await alice.addContact(bob);
      await bob.addContact(alice);
      await alice.addContact(carol);
      await carol.addContact(alice);
    });

    tearDown(() async {
      await alice.close();
      await bob.close();
      await carol.close();
      await tmp.delete(recursive: true);
    });

    AttachmentRecord dummyAttachment(String msgId, String convId,
        {String? attachmentId = 'att-1',
        AttachmentTransferState state = AttachmentTransferState.committed}) {
      return AttachmentRecord(
        messageId: msgId,
        conversationId: convId,
        outgoing: true,
        attachmentId: attachmentId,
        key: Uint8List(32),
        digest: Uint8List(32),
        size: 16,
        paddedSize: 4096,
        ciphertextSize: 4112,
        name: 'file.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
        transferState: state,
        createdAt: DateTime.now(),
      );
    }

    test('failed old held message does not fail a new message in the same chat',
        () async {
      final sent = <Map<String, dynamic>>[];
      final api = ApiClient(
        baseUrl: 'https://api.example.test',
        onTokens: (_) async {},
        httpClient: MockClient((req) async {
          switch (req.url.path) {
            case '/v1/keys/claim':
              return _json(bob.claimResponse());
            case '/v1/envelopes':
              final body = jsonDecode(req.body) as Map<String, dynamic>;
              sent.add(body);
              return _json({
                'message_id': 'msg-${sent.length}',
                'accepted_at': DateTime.now().toUtc().toIso8601String(),
                'status': 'accepted',
                'envelopes': [],
              }, 201);
          }
          return _err('not_found', 404);
        }),
      )..restore(SessionTokens(
          accessToken: 'tok',
          accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
          refreshToken: 'ref',
          refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
          userId: 'alice',
          deviceId: 'dev-alice',
        ));

      // Bob has an older unreachable attachment whose re-upload fails with
      // quota_exceeded (permanent failure).
      final attSvc = _FakeAttachmentService(
        onEnsureUploaded: (_) =>
            throw ApiException(413, 'quota_exceeded', message: 'quota'),
      );
      final m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
        attachments: attSvc,
      );
      addTearDown(m.dispose);

      const oldId = 'old-unreachable-att';
      await alice.repo.write((w) async {
        await alice.repo.saveOutgoing(
          w,
          ChatMessage(
            id: oldId,
            conversationId: Conversation.directId('bob'),
            outgoing: true,
            body: '',
            sentAt: DateTime.now(),
            status: MessageStatus.unreachable,
          ),
        );
        await alice.repo.saveAttachment(
            w, dummyAttachment(oldId, Conversation.directId('bob')));
      });

      final newId = await m.sendText('bob', 'fresh message');
      await m.flushOutbox();

      expect((await alice.repo.message(oldId))!.status, MessageStatus.failed);
      expect((await alice.repo.message(newId))!.status, MessageStatus.sent);
      expect(sent, hasLength(1));
    });

    test('poisoned pending in one chat does not block outbox receipts or '
        'other chats', () async {
      final sentPeers = <String>[];
      final api = ApiClient(
        baseUrl: 'https://api.example.test',
        onTokens: (_) async {},
        httpClient: MockClient((req) async {
          switch (req.url.path) {
            case '/v1/keys/claim':
              final uid =
                  (jsonDecode(req.body) as Map<String, dynamic>)['user_id'];
              return _json(
                  uid == 'carol' ? carol.claimResponse() : bob.claimResponse());
            case '/v1/envelopes':
              final body = jsonDecode(req.body) as Map<String, dynamic>;
              sentPeers.add(body['recipient_user_id'] as String);
              return _json({
                'message_id': 'msg-${sentPeers.length}',
                'accepted_at': DateTime.now().toUtc().toIso8601String(),
                'status': 'accepted',
                'envelopes': [],
              }, 201);
          }
          return _err('not_found', 404);
        }),
      )..restore(SessionTokens(
          accessToken: 'tok',
          accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
          refreshToken: 'ref',
          refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
          userId: 'alice',
          deviceId: 'dev-alice',
        ));

      final attSvc = _FakeAttachmentService(
        onEnsureUploaded: (_) =>
            throw StateError('local ciphertext missing for bob-poison'),
      );
      final m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
        attachments: attSvc,
      );
      addTearDown(m.dispose);

      // 1) Poisoned unencrypted pending attachment in Bob's chat, followed by
      // a healthy pending text in the SAME chat (must not be poisoned either).
      const poisonId = 'bob-poison';
      const bobHealthyId = 'bob-healthy';
      await alice.repo.write((w) async {
        await alice.repo.saveOutgoing(
          w,
          ChatMessage(
            id: poisonId,
            conversationId: Conversation.directId('bob'),
            outgoing: true,
            body: '',
            sentAt: DateTime.now(),
            status: MessageStatus.pending,
          ),
        );
        await alice.repo.saveAttachment(
            w, dummyAttachment(poisonId, Conversation.directId('bob')));
        await alice.repo.saveOutgoing(
          w,
          ChatMessage(
            id: bobHealthyId,
            conversationId: Conversation.directId('bob'),
            outgoing: true,
            body: 'still works',
            sentAt: DateTime.now(),
            status: MessageStatus.pending,
          ),
        );
      });

      // 2) Healthy unencrypted pending text in Carol's chat.
      const carolMsgId = 'carol-pending';
      await alice.repo.storeOutgoing(ChatMessage(
        id: carolMsgId,
        conversationId: Conversation.directId('carol'),
        outgoing: true,
        body: 'hi carol',
        sentAt: DateTime.now(),
        status: MessageStatus.pending,
      ));

      // 3) Already-encrypted silent read receipt in outbox (must go first).
      await alice.repo.db.insert('outbox', {
        'client_message_id': 'receipt-1',
        'message_id': '',
        'peer': 'receipt-peer',
        'device_id': 'dev-receipt',
        'ciphertext': Uint8List.fromList([3, 1, 2]),
        'created_at': DateTime.now().millisecondsSinceEpoch,
        'silent': 1,
      });

      await m.flushOutbox();

      expect(
          (await alice.repo.message(poisonId))!.status, MessageStatus.failed);
      expect(
          (await alice.repo.message(bobHealthyId))!.status, MessageStatus.sent);
      expect(
          (await alice.repo.message(carolMsgId))!.status, MessageStatus.sent);
      // Existing outbox (receipt) went before newly prepared messages.
      expect(sentPeers.first, 'receipt-peer');
      expect(sentPeers.sublist(1), containsAll(['bob', 'carol']));
    });

    test('text in group B is saved and sent while group A attachment upload '
        'is in progress', () async {
      final sentGroups = <String>[];
      final api = ApiClient(
        baseUrl: 'https://api.example.test',
        onTokens: (_) async {},
        httpClient: MockClient((req) async {
          switch (req.url.path) {
            case '/v1/keys/claim':
              return _json(bob.claimResponse());
            case '/v1/envelopes':
              return _json({
                'message_id': 'skdm-1',
                'accepted_at': DateTime.now().toUtc().toIso8601String(),
                'status': 'accepted',
                'envelopes': [],
              }, 201);
            case '/v1/groups/gA/messages':
              sentGroups.add('gA');
              return _json({
                'message_id': 'gA-1',
                'accepted_at': DateTime.now().toUtc().toIso8601String(),
                'undelivered_user_ids': [],
              }, 201);
            case '/v1/groups/gB/messages':
              sentGroups.add('gB');
              return _json({
                'message_id': 'gB-1',
                'accepted_at': DateTime.now().toUtc().toIso8601String(),
                'undelivered_user_ids': [],
              }, 201);
          }
          return _err('not_found', 404);
        }),
      )..restore(SessionTokens(
          accessToken: 'tok',
          accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
          refreshToken: 'ref',
          refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
          userId: 'alice',
          deviceId: 'dev-alice',
        ));

      for (final gid in ['gA', 'gB']) {
        await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
              w,
              {
                'group_id': gid,
                'version': 1,
                'owner_id': 'alice',
                'closed': false,
                'my_role': 'owner',
                'my_joined_version': 0,
                'members': [
                  {
                    'user_id': 'alice',
                    'display_name': 'Alice',
                    'role': 'owner',
                    'joined_version': 0,
                    'devices': [
                      {
                        'device_id': alice.deviceId,
                        'identity_key':
                            base64Encode(alice.keys.identityPublicKey),
                      }
                    ],
                  },
                  {
                    'user_id': 'bob',
                    'display_name': 'Bob',
                    'role': 'member',
                    'joined_version': 1,
                    'devices': [
                      {
                        'device_id': bob.deviceId,
                        'identity_key':
                            base64Encode(bob.keys.identityPublicKey),
                      }
                    ],
                  },
                ],
              },
              name: gid,
            ));
      }

      final uploadStarted = Completer<void>();
      final uploadGate = Completer<void>();
      final attRecord =
          dummyAttachment('att-gA', Conversation.groupConversationId('gA'));
      final attSvc = _FakeAttachmentService(
        onEnsureUploaded: (_) async {
          if (!uploadStarted.isCompleted) uploadStarted.complete();
          await uploadGate.future;
          return attRecord;
        },
      );
      final m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
        attachments: attSvc,
      );
      addTearDown(m.dispose);

      // Seed uploading attachment in gA and start its slow upload.
      await alice.repo.write((w) async {
        await alice.repo.saveOutgoing(
          w,
          ChatMessage(
            id: 'att-gA',
            conversationId: Conversation.groupConversationId('gA'),
            outgoing: true,
            body: '',
            sentAt: DateTime.now(),
            status: MessageStatus.uploading,
          ),
        );
        await alice.repo.saveAttachment(w, attRecord);
      });
      final uploadFuture = m.groups.finishGroupAttachmentSend('gA', 'att-gA');
      await uploadStarted.future;

      // While gA upload is blocked, sending to gB succeeds immediately.
      final gBMsgId = await m.sendGroupText('gB', 'hello gB');
      await m.flushOutbox();
      expect((await alice.repo.message(gBMsgId))!.status, MessageStatus.sent);
      expect(sentGroups, ['gB']);

      // Unblock gA upload and finish cleanly.
      uploadGate.complete();
      await uploadFuture;
      await m.flushOutbox();
      expect((await alice.repo.message('att-gA'))!.status, MessageStatus.sent);
      expect(sentGroups, ['gB', 'gA']);
    });

    test('group attachment waits behind earlier pending text when claim is '
        'rate_limited, then sends in strict order (text first, attachment '
        'second)', () async {
      var rateLimited = true;
      var now = DateTime(2026, 12, 18, 12, 0, 0);
      final sentDirect = <Map<String, dynamic>>[];
      final sentGroup = <Map<String, dynamic>>[];

      final api = ApiClient(
        baseUrl: 'https://api.example.test',
        onTokens: (_) async {},
        httpClient: MockClient((req) async {
          switch (req.url.path) {
            case '/v1/keys/claim':
              if (rateLimited) return _err('rate_limited', 429);
              return _json(bob.claimResponse());
            case '/v1/envelopes':
              sentDirect.add(jsonDecode(req.body) as Map<String, dynamic>);
              return _json({
                'message_id': 'skdm-${sentDirect.length}',
                'accepted_at': now.toUtc().toIso8601String(),
                'status': 'accepted',
                'envelopes': [],
              }, 201);
            case '/v1/groups/g1/messages':
              sentGroup.add(jsonDecode(req.body) as Map<String, dynamic>);
              return _json({
                'message_id': 'gmsg-${sentGroup.length}',
                'accepted_at': now.toUtc().toIso8601String(),
                'undelivered_user_ids': [],
              }, 201);
          }
          return _err('not_found', 404);
        }),
      )..restore(SessionTokens(
          accessToken: 'tok',
          accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
          refreshToken: 'ref',
          refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
          userId: 'alice',
          deviceId: 'dev-alice',
        ));

      await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
            w,
            {
              'group_id': 'g1',
              'version': 1,
              'owner_id': 'alice',
              'closed': false,
              'my_role': 'owner',
              'my_joined_version': 0,
              'members': [
                {
                  'user_id': 'alice',
                  'display_name': 'Alice',
                  'role': 'owner',
                  'joined_version': 0,
                  'devices': [
                    {
                      'device_id': alice.deviceId,
                      'identity_key':
                          base64Encode(alice.keys.identityPublicKey),
                    }
                  ],
                },
                {
                  'user_id': 'bob',
                  'display_name': 'Bob',
                  'role': 'member',
                  'joined_version': 1,
                  'devices': [
                    {
                      'device_id': bob.deviceId,
                      'identity_key': base64Encode(bob.keys.identityPublicKey),
                    }
                  ],
                },
              ],
            },
            name: 'Team',
          ));

      final attRecord =
          dummyAttachment('att-2', Conversation.groupConversationId('g1'));
      final attSvc =
          _FakeAttachmentService(onEnsureUploaded: (_) async => attRecord);
      final m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
        attachments: attSvc,
        clock: () => now,
      );
      addTearDown(m.dispose);

      // 1) Text M1 hits rate_limited on claim -> stays pending.
      final textId = await m.sendGroupText('g1', 'first text');
      await m.flushOutbox();
      expect((await alice.repo.message(textId))!.status, MessageStatus.pending);

      // 2) Attachment M2 finishes uploading while M1 is still rate-limited ->
      // must NOT overtake M1 in outbox; stays pending behind M1.
      await alice.repo.write((w) async {
        await alice.repo.saveOutgoing(
          w,
          ChatMessage(
            id: 'att-2',
            conversationId: Conversation.groupConversationId('g1'),
            outgoing: true,
            body: 'caption',
            sentAt: now,
            status: MessageStatus.uploading,
          ),
        );
        await alice.repo.saveAttachment(w, attRecord);
      });
      await m.groups.finishGroupAttachmentSend('g1', 'att-2');
      await m.flushOutbox();
      expect((await alice.repo.message('att-2'))!.status, MessageStatus.pending);
      expect(await alice.repo.outbox(), isEmpty);
      expect(sentGroup, isEmpty);

      // 3) Rate limit clears and backoff window elapses -> flush sends text
      // FIRST, then attachment SECOND.
      rateLimited = false;
      now = now.add(const Duration(seconds: 65));
      await m.flushOutbox();

      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      expect((await alice.repo.message('att-2'))!.status, MessageStatus.sent);
      expect(sentDirect, hasLength(1));
      expect(sentGroup, hasLength(2));

      final skdmEnv =
          (sentDirect.single['messages'] as List).single as Map<String, dynamic>;
      final skdmJson = jsonDecode(await bob.decryptFrom(
          alice, base64Decode(skdmEnv['ciphertext'] as String))) as Map;
      final distId = skdmJson['distribution_id'] as String;
      final skdmBytes = base64Decode(skdmJson['skdm'] as String);
      await bob.store.unit<void>(
        (u) => u.processSenderKeyDistribution(
            alice.deviceId, distId, Uint8List.fromList(skdmBytes)),
      );

      final types = <String>[];
      for (final g in sentGroup) {
        final ct = base64Decode(g['ciphertext'] as String);
        final plain = await bob.store.unit<Uint8List>(
            (u) => u.decryptGroup(alice.deviceId, distId, ct));
        types.add((jsonDecode(utf8.decode(plain)) as Map)['type'] as String);
      }
      expect(types, ['group_text', 'group_file']);
    });
  });
}

class _FakeAttachmentService implements AttachmentService {
  _FakeAttachmentService({required this.onEnsureUploaded});

  final Future<AttachmentRecord> Function(String messageId) onEnsureUploaded;
  final _inFlight = <String>{};

  @override
  bool isUploading(String messageId) => _inFlight.contains(messageId);

  @override
  bool needsUpload(AttachmentRecord att) =>
      att.attachmentId == null ||
      (att.transferState != AttachmentTransferState.committed &&
          att.transferState != AttachmentTransferState.done);

  @override
  Future<AttachmentRecord> ensureUploadedForSend(String messageId) {
    _inFlight.add(messageId);
    return onEnsureUploaded(messageId)
        .whenComplete(() => _inFlight.remove(messageId));
  }

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
