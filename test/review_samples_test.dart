import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/domain/review_samples.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/signal_store.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/storage/app_db.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:messenger/ui/chat_screen.dart';

import 'support/test_db.dart';

const _userId = '11111111-1111-4111-8111-111111111111';
const _deviceId = '22222222-2222-4222-8222-222222222222';
const _contactId = '66666666-6666-4666-8666-666666666666';
const _contactDeviceId = '33333333-3333-4333-8333-333333333333';
const _groupId = '44444444-4444-4444-8444-444444444444';
const _otherGroupId = '55555555-5555-4555-8555-555555555555';

SessionTokens _tokens() => SessionTokens(
      accessToken: 'tok',
      accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
      refreshToken: 'ref',
      refreshExpiresAt: DateTime.now().add(const Duration(days: 7)),
      userId: _userId,
      deviceId: _deviceId,
    );

Map<String, dynamic> _contactJson({
  String userId = _contactId,
  String displayName = 'Test Contact',
}) =>
    {
      'user_id': userId,
      'display_name': displayName,
      'since': '2026-12-30T10:00:00Z',
      'devices': [
        {
          'device_id': _contactDeviceId,
          'identity_key': base64Encode(List<int>.filled(33, 5)),
        },
      ],
    };

Map<String, dynamic> _groupJson({
  String groupId = _groupId,
  String ownerId = _contactId,
  bool closed = false,
  String? myRole = 'member',
  int version = 1,
  int myJoinedVersion = 1,
}) =>
    {
      'group_id': groupId,
      'version': version,
      'owner_id': ownerId,
      'closed': closed,
      'my_role': myRole,
      'my_joined_version': myJoinedVersion,
      'members': [
        {
          'user_id': ownerId,
          'display_name': 'Test Contact',
          'role': 'owner',
          'joined_version': 0,
          'devices': [
            {
              'device_id': _contactDeviceId,
              'identity_key': base64Encode(List<int>.filled(33, 5)),
            },
          ],
        },
        if (myRole != null)
          {
            'user_id': _userId,
            'display_name': 'Reviewer',
            'role': myRole,
            'joined_version': myJoinedVersion,
            'devices': const [],
          },
      ],
    };

void main() {
  group('ReviewSamplesService', () {
  late Directory tmp;
  late AppDb db;
  late ChatRepository repo;
  late MemoryStore kv;
  late SignalStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('review_samples_test');
    kv = MemoryStore();
    db = await AppDb.open(
      userId: _userId,
      secrets: kv,
      opener: ffiOpener,
      directory: tmp.path,
    );
    repo = ChatRepository(db.db);
    final keys = DeviceKeyStore(kv, _userId);
    final mat = await keys.pendingOrGenerate();
    await keys.activate(mat);
    store = await SignalStore.open(db.db, _deviceId, keys);
  });

  tearDown(() async {
    await repo.dispose();
    await db.close();
    await tmp.delete(recursive: true);
  });

  Messenger buildMessenger(
    Future<http.Response> Function(http.Request req) handler, {
    DateTime Function()? clock,
  }) {
    final api = ApiClient(
      baseUrl: 'https://api.test',
      onTokens: (_) async {},
      httpClient: MockClient(handler),
    )..restore(_tokens());
    return Messenger(
      api: api,
      repo: repo,
      store: store,
      userId: _userId,
      deviceId: _deviceId,
      clock: clock,
    );
  }

  Future<void> seedContactAndGroup({
    bool withContact = true,
    bool withGroup = true,
    String? groupName,
    String groupId = _groupId,
    bool closed = false,
    String? myRole = 'member',
  }) async {
    if (withContact) {
      await repo.upsertContact(_contactJson());
    }
    if (withGroup) {
      await repo.write((w) => repo.upsertGroupSnapshot(
            w,
            _groupJson(groupId: groupId, closed: closed, myRole: myRole),
            name: groupName,
            recordJoinedNotice: true,
          ));
    }
  }

  test(
      'review account: seeds group title and sample messages in order, read, empty outbox',
      () async {
    await seedContactAndGroup();
    var meCalls = 0;
    final fixedNow = DateTime.utc(2026, 12, 30, 12, 0);
    final m = buildMessenger((req) async {
      if (req.url.path == '/v1/me') {
        meCalls++;
        return http.Response(
          jsonEncode({
            'user_id': _userId,
            'display_name': 'Reviewer',
            'review': {
              'contact_user_id': _contactId,
              'group_id': _groupId,
            },
          }),
          200,
        );
      }
      fail('unexpected request: ${req.method} ${req.url.path}');
    }, clock: () => fixedNow);
    addTearDown(m.dispose);

    expect(await m.seedReviewSamples(), isTrue);
    expect(meCalls, 1);
    expect(await repo.hasReviewSamplesSeeded(), isTrue);

    // Group title set.
    final group = await repo.group(_groupId);
    expect(group!.name, ReviewSamplesService.groupName);

    // Direct chat messages (returned newest-first by repo.messages).
    final directConv = Conversation.directId(_contactId);
    final directMsgs = (await repo.messages(directConv, limit: 50))
        .reversed
        .toList();
    expect(directMsgs, hasLength(4));
    expect(directMsgs.first.outgoing, isFalse);
    expect(directMsgs.first.body, contains('sample'));
    expect(directMsgs.first.body, contains('Test Contact does not reply'));
    expect(directMsgs.where((msg) => msg.outgoing), hasLength(2));
    expect(directMsgs.where((msg) => !msg.outgoing), hasLength(2));

    // Strictly ascending seq and sentAt.
    for (var i = 1; i < directMsgs.length; i++) {
      expect(directMsgs[i].seq!, greaterThan(directMsgs[i - 1].seq!));
      expect(
        directMsgs[i].sentAt.isAfter(directMsgs[i - 1].sentAt),
        isTrue,
      );
    }

    // Incoming already read, outgoing in final `sent` status, valid report UUIDs.
    for (final msg in directMsgs) {
      expect(isValidReportMessageId(msg.id), isTrue);
      if (msg.outgoing) {
        expect(msg.status, MessageStatus.sent);
        expect(msg.senderUserId, isNull);
        expect(msg.readAt, isNull);
      } else {
        expect(msg.status, MessageStatus.received);
        expect(msg.senderUserId, _contactId);
        expect(msg.readAt, isNotNull);
      }
    }

    // Group chat messages (after the initial joined system notice).
    final groupConv = Conversation.groupConversationId(_groupId);
    final allGroupMsgs = (await repo.messages(groupConv, limit: 50))
        .reversed
        .toList();
    final groupSamples =
        allGroupMsgs.where((msg) => msg.status != MessageStatus.system).toList();
    expect(groupSamples, hasLength(4));
    expect(groupSamples.first.outgoing, isFalse);
    expect(groupSamples.first.body, contains('sample'));
    expect(groupSamples.first.body, contains('Test Contact does not reply'));
    expect(groupSamples.where((msg) => msg.outgoing), hasLength(2));
    expect(groupSamples.where((msg) => !msg.outgoing), hasLength(2));
    for (var i = 1; i < groupSamples.length; i++) {
      expect(groupSamples[i].seq!, greaterThan(groupSamples[i - 1].seq!));
      expect(
        groupSamples[i].sentAt.isAfter(groupSamples[i - 1].sentAt),
        isTrue,
      );
    }
    for (final msg in groupSamples) {
      expect(isValidReportMessageId(msg.id), isTrue);
      if (msg.outgoing) {
        expect(msg.status, MessageStatus.sent);
        expect(msg.senderUserId, isNull);
      } else {
        expect(msg.status, MessageStatus.received);
        expect(msg.senderUserId, _contactId);
        expect(msg.readAt, isNotNull);
      }
    }

    // No unread messages in either chat and nothing in the outbox.
    expect((await repo.chat(directConv))!.conversation.unreadCount, 0);
    expect((await repo.chat(groupConv))!.conversation.unreadCount, 0);
    expect(await repo.unreadIncomingIds(directConv), isEmpty);
    expect(await repo.unreadIncomingIds(groupConv), isEmpty);
    expect(await repo.outbox(), isEmpty);

    // Incoming sample messages are reportable in both chats.
    final reportableDirect =
        await repo.reportableMessages(directConv, senderUserId: _contactId);
    expect(reportableDirect, hasLength(2));
    final reportableGroup =
        await repo.reportableMessages(groupConv, senderUserId: _contactId);
    expect(reportableGroup, hasLength(2));
  });

  test('repeated sync and restart: no duplicates and no further /v1/me call',
      () async {
    await seedContactAndGroup();
    var meCalls = 0;
    Future<http.Response> handler(http.Request req) async {
      if (req.url.path == '/v1/me') {
        meCalls++;
        return http.Response(
          jsonEncode({
            'user_id': _userId,
            'display_name': 'Reviewer',
            'review': {
              'contact_user_id': _contactId,
              'group_id': _groupId,
            },
          }),
          200,
        );
      }
      fail('unexpected request: ${req.method} ${req.url.path}');
    }

    final m1 = buildMessenger(handler);
    expect(await m1.seedReviewSamples(), isTrue);
    expect(await m1.seedReviewSamples(), isFalse);
    expect(meCalls, 1);
    m1.dispose();

    // Simulate app restart: new Messenger over the same DB.
    final m2 = buildMessenger(handler);
    addTearDown(m2.dispose);
    expect(await m2.seedReviewSamples(), isFalse);
    expect(meCalls, 1);

    final directMsgs =
        await repo.messages(Conversation.directId(_contactId), limit: 50);
    final groupMsgs = (await repo.messages(
            Conversation.groupConversationId(_groupId),
            limit: 50))
        .where((msg) => msg.status != MessageStatus.system)
        .toList();
    expect(directMsgs, hasLength(4));
    expect(groupMsgs, hasLength(4));
  });

  test('ordinary account with named groups never calls /v1/me', () async {
    await seedContactAndGroup(groupName: 'Family');
    var meCalls = 0;
    final m = buildMessenger((req) async {
      meCalls++;
      return http.Response('{}', 200);
    });
    addTearDown(m.dispose);

    expect(await m.seedReviewSamples(), isFalse);
    expect(meCalls, 0);
    expect(await repo.hasReviewSamplesSeeded(), isFalse);
    expect(await repo.messages(Conversation.directId(_contactId), limit: 50),
        isEmpty);
    expect((await repo.group(_groupId))!.name, 'Family');
  });

  test('ordinary account with unnamed active group gets nothing', () async {
    await seedContactAndGroup();
    var meCalls = 0;
    final m = buildMessenger((req) async {
      if (req.url.path == '/v1/me') {
        meCalls++;
        return http.Response(
          jsonEncode({'user_id': _userId, 'display_name': 'Alice'}),
          200,
        );
      }
      fail('unexpected request: ${req.method} ${req.url.path}');
    });
    addTearDown(m.dispose);

    expect(await m.seedReviewSamples(), isFalse);
    expect(meCalls, 1);
    expect(await repo.hasReviewSamplesSeeded(), isFalse);
    expect((await repo.group(_groupId))!.name, '');
    expect(await repo.messages(Conversation.directId(_contactId), limit: 50),
        isEmpty);
    final groupSamples = (await repo.messages(
            Conversation.groupConversationId(_groupId),
            limit: 50))
        .where((msg) => msg.status != MessageStatus.system)
        .toList();
    expect(groupSamples, isEmpty);
  });

  test('/v1/me failure does not mark seeded; next sync creates samples',
      () async {
    await seedContactAndGroup();
    var meCalls = 0;
    final m = buildMessenger((req) async {
      if (req.url.path == '/v1/me') {
        meCalls++;
        if (meCalls == 1) {
          return http.Response(
            jsonEncode({
              'error': {'code': 'internal', 'message': 'boom'}
            }),
            500,
          );
        }
        return http.Response(
          jsonEncode({
            'user_id': _userId,
            'display_name': 'Reviewer',
            'review': {
              'contact_user_id': _contactId,
              'group_id': _groupId,
            },
          }),
          200,
        );
      }
      fail('unexpected request: ${req.method} ${req.url.path}');
    });
    addTearDown(m.dispose);

    await expectLater(m.seedReviewSamples(), throwsA(isA<ApiException>()));
    expect(await repo.hasReviewSamplesSeeded(), isFalse);
    expect((await repo.group(_groupId))!.name, '');
    expect(await repo.messages(Conversation.directId(_contactId), limit: 50),
        isEmpty);

    // Retry succeeds cleanly.
    expect(await m.seedReviewSamples(), isTrue);
    expect(meCalls, 2);
    expect(await repo.hasReviewSamplesSeeded(), isTrue);
    expect((await repo.group(_groupId))!.name, ReviewSamplesService.groupName);
    expect(await repo.messages(Conversation.directId(_contactId), limit: 50),
        hasLength(4));
  });

  test('crash mid-transaction rolls back everything; next attempt succeeds',
      () async {
    await seedContactAndGroup();
    var meCalls = 0;
    final m = buildMessenger((req) async {
      if (req.url.path == '/v1/me') {
        meCalls++;
        return http.Response(
          jsonEncode({
            'user_id': _userId,
            'display_name': 'Reviewer',
            'review': {
              'contact_user_id': _contactId,
              'group_id': _groupId,
            },
          }),
          200,
        );
      }
      fail('unexpected request: ${req.method} ${req.url.path}');
    });
    addTearDown(m.dispose);

    m.reviewSamples.onBeforeCommit = (_) async {
      throw StateError('simulated crash before commit');
    };
    await expectLater(m.seedReviewSamples(), throwsStateError);

    // Nothing committed: no title, no messages, no marker.
    expect(await repo.hasReviewSamplesSeeded(), isFalse);
    expect((await repo.group(_groupId))!.name, '');
    expect(await repo.messages(Conversation.directId(_contactId), limit: 50),
        isEmpty);
    final groupSamplesAfterCrash = (await repo.messages(
            Conversation.groupConversationId(_groupId),
            limit: 50))
        .where((msg) => msg.status != MessageStatus.system)
        .toList();
    expect(groupSamplesAfterCrash, isEmpty);

    // Next attempt succeeds completely.
    m.reviewSamples.onBeforeCommit = null;
    expect(await m.seedReviewSamples(), isTrue);
    expect(meCalls, 2);
    expect(await repo.hasReviewSamplesSeeded(), isTrue);
    expect((await repo.group(_groupId))!.name, ReviewSamplesService.groupName);
    expect(await repo.messages(Conversation.directId(_contactId), limit: 50),
        hasLength(4));
    final groupSamples = (await repo.messages(
            Conversation.groupConversationId(_groupId),
            limit: 50))
        .where((msg) => msg.status != MessageStatus.system)
        .toList();
    expect(groupSamples, hasLength(4));
  });

  test('existing group name is not overwritten when seeding', () async {
    // Review group already has a name, while another unnamed active group
    // causes /v1/me to be checked.
    await seedContactAndGroup(groupName: 'Custom Name');
    await repo.write((w) => repo.upsertGroupSnapshot(
          w,
          _groupJson(groupId: _otherGroupId),
          recordJoinedNotice: false,
        ));

    final m = buildMessenger((req) async {
      if (req.url.path == '/v1/me') {
        return http.Response(
          jsonEncode({
            'user_id': _userId,
            'display_name': 'Reviewer',
            'review': {
              'contact_user_id': _contactId,
              'group_id': _groupId,
            },
          }),
          200,
        );
      }
      fail('unexpected request: ${req.method} ${req.url.path}');
    });
    addTearDown(m.dispose);

    expect(await m.seedReviewSamples(), isTrue);
    expect((await repo.group(_groupId))!.name, 'Custom Name');
    expect((await repo.group(_otherGroupId))!.name, '');
    expect(await repo.messages(Conversation.directId(_contactId), limit: 50),
        hasLength(4));
  });

  test('missing contact or inactive review group skips seeding without marker',
      () async {
    // 1. Group exists, but contact is missing.
    await seedContactAndGroup(withContact: false, withGroup: true);
    final m = buildMessenger((req) async {
      if (req.url.path == '/v1/me') {
        return http.Response(
          jsonEncode({
            'user_id': _userId,
            'display_name': 'Reviewer',
            'review': {
              'contact_user_id': _contactId,
              'group_id': _groupId,
            },
          }),
          200,
        );
      }
      fail('unexpected request: ${req.method} ${req.url.path}');
    });
    addTearDown(m.dispose);

    expect(await m.seedReviewSamples(), isFalse);
    expect(await repo.hasReviewSamplesSeeded(), isFalse);
    expect((await repo.group(_groupId))!.name, '');

    // 2. Contact exists, review group is inactive (user left), while another
    // unnamed active group triggers /v1/me.
    await repo.upsertContact(_contactJson());
    await repo.write((w) async {
      await repo.upsertGroupSnapshot(
        w,
        _groupJson(groupId: _groupId, myRole: null),
        recordJoinedNotice: false,
      );
      await repo.upsertGroupSnapshot(
        w,
        _groupJson(groupId: _otherGroupId),
        recordJoinedNotice: false,
      );
    });

    expect(await m.seedReviewSamples(), isFalse);
    expect(await repo.hasReviewSamplesSeeded(), isFalse);
    expect((await repo.group(_groupId))!.name, '');
    expect(await repo.messages(Conversation.directId(_contactId), limit: 50),
        isEmpty);
  });

  test('markRead on chat with sample messages sends no read receipt', () async {
    await seedContactAndGroup();
    final requests = <String>[];
    final m = buildMessenger((req) async {
      requests.add('${req.method} ${req.url.path}');
      if (req.url.path == '/v1/me') {
        return http.Response(
          jsonEncode({
            'user_id': _userId,
            'display_name': 'Reviewer',
            'review': {
              'contact_user_id': _contactId,
              'group_id': _groupId,
            },
          }),
          200,
        );
      }
      fail('unexpected request: ${req.method} ${req.url.path}');
    });
    addTearDown(m.dispose);

    expect(await m.seedReviewSamples(), isTrue);
    requests.clear();

    await m.markRead(_contactId);
    expect(requests, isEmpty);
    expect(await repo.outbox(), isEmpty);
  });
  });

  testWidgets('opening ChatScreen with sample messages sends no read receipt',
      (tester) async {
    final directConv = Conversation.directId(_contactId);
    late ChatSummary summary;
    late List<ChatMessage> history;
    final markReadCalls = <String>[];

    await tester.runAsync(() async {
      final tmp = await Directory.systemTemp.createTemp('review_samples_ui');
      final kv = MemoryStore();
      final db = await AppDb.open(
        userId: _userId,
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
      );
      final repo = ChatRepository(db.db);
      final keys = DeviceKeyStore(kv, _userId);
      final mat = await keys.pendingOrGenerate();
      await keys.activate(mat);
      final store = await SignalStore.open(db.db, _deviceId, keys);
      final api = ApiClient(
        baseUrl: 'https://api.test',
        onTokens: (_) async {},
        httpClient: MockClient((req) async {
          if (req.url.path == '/v1/me') {
            return http.Response(
              jsonEncode({
                'user_id': _userId,
                'display_name': 'Reviewer',
                'review': {
                  'contact_user_id': _contactId,
                  'group_id': _groupId,
                },
              }),
              200,
            );
          }
          fail('unexpected request: ${req.method} ${req.url.path}');
        }),
      )..restore(_tokens());
      final m = Messenger(
        api: api,
        repo: repo,
        store: store,
        userId: _userId,
        deviceId: _deviceId,
      );
      try {
        await repo.upsertContact(_contactJson());
        await repo.write((w) => repo.upsertGroupSnapshot(
              w,
              _groupJson(),
              recordJoinedNotice: true,
            ));
        expect(await m.seedReviewSamples(), isTrue);
        summary = (await repo.chat(directConv))!;
        history = await repo.messages(directConv, limit: 50);
      } finally {
        m.dispose();
        await repo.dispose();
        await db.close();
        await tmp.delete(recursive: true);
      }
    });

    expect(summary.conversation.unreadCount, 0);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        messengerProvider
            .overrideWith((ref) async => _ReadSpyMessenger(markReadCalls)),
        conversationProvider(directConv)
            .overrideWith((ref) => Stream.value(summary)),
        messagesProvider(directConv)
            .overrideWith(() => _StaticHistory(directConv, history)),
        readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
      ],
      child: MaterialApp(
        localizationsDelegates: S.delegates,
        supportedLocales: S.supportedLocales,
        home: ChatScreen(conversationId: directConv),
      ),
    ));
    await tester.pump();
    await tester.pump();

    expect(markReadCalls, isEmpty);
  });
}

class _ReadSpyMessenger implements Messenger {
  _ReadSpyMessenger(this.calls);
  final List<String> calls;

  @override
  Future<void> markRead(String peer) async => calls.add(peer);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StaticHistory extends MessageHistory {
  _StaticHistory(super.conversationId, this._items);
  final List<ChatMessage> _items;

  @override
  Future<List<ChatMessage>> build() async => _items;
}
