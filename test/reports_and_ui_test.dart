import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/passkeys.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/lifecycle.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/providers.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:messenger/ui/blocked_users_screen.dart';
import 'package:messenger/ui/chat_screen.dart';
import 'package:messenger/ui/chats_screen.dart';
import 'package:messenger/ui/contact_screen.dart';
import 'package:messenger/ui/delete_account_screen.dart';
import 'package:messenger/ui/device_screens.dart';
import 'package:messenger/ui/report_screen.dart';
import 'package:messenger/ui/signup_screen.dart';
import 'package:messenger/ui/welcome_screen.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();

Widget _wrap(Widget child, {List<Override> overrides = const []}) =>
    ProviderScope(
      key: UniqueKey(),
      overrides: overrides,
      child: MaterialApp(
        locale: const Locale('en'),
        supportedLocales: S.supportedLocales,
        localizationsDelegates: const [
          S.delegate,
          DefaultMaterialLocalizations.delegate,
          DefaultWidgetsLocalizations.delegate,
        ],
        home: child,
      ),
    );

class _FakePasskeys implements PasskeyGateway {
  @override
  Future<Map<String, dynamic>> create(Map<String, dynamic> options) async =>
      {'id': 'cred-1'};

  @override
  Future<Map<String, dynamic>> get(Map<String, dynamic> options) async =>
      {'id': 'cred-1'};
}

class _FakeRepo implements ChatRepository {
  _FakeRepo({this.reportable = const []});

  final List<ChatMessage> reportable;

  @override
  Future<List<ChatMessage>> reportableMessages(
    String conversationId, {
    String? senderUserId,
    int limit = 100,
  }) async =>
      [
        for (final m in reportable)
          if (senderUserId == null || m.senderUserId == senderUserId) m,
      ];

  @override
  Future<List<Contact>> contacts() async => const [];

  @override
  Future<List<GroupMember>> groupMembers(String groupId) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeMessenger implements Messenger {
  _FakeMessenger({
    required this.userId,
    required this.repo,
    this.onSubmitReport,
    this.onBlock,
    this.onUnblock,
  });

  @override
  final String userId;

  @override
  final ChatRepository repo;

  final Future<ReportResult> Function(ReportSubmission s)? onSubmitReport;
  final Future<BlockedUser> Function(String userId)? onBlock;
  final Future<void> Function(String userId)? onUnblock;

  @override
  Future<ReportResult> submitReport(ReportSubmission submission) =>
      onSubmitReport!(submission);

  @override
  Future<BlockedUser> blockUser(String userId) => onBlock!(userId);

  @override
  Future<void> unblockUser(String userId) => onUnblock!(userId);

  @override
  Future<void> markRead(String peer) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FixedHistory extends MessageHistory {
  _FixedHistory(super.conversationId, this._items);
  final List<ChatMessage> _items;

  @override
  Future<List<ChatMessage>> build() async => _items;
}

class _FixedLifecycle extends AppLifecycle {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;
}

ApiClient _apiWith(MockClient client, {SessionTokens? tokens}) => ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: client,
      onTokens: (_) async {},
    )..restore(tokens);

SessionTokens _session(String userId, String deviceId) => SessionTokens(
      accessToken: 'tok',
      accessExpiresAt: DateTime.now().add(const Duration(days: 1)),
      refreshToken: 'ref',
      refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
      userId: userId,
      deviceId: deviceId,
    );

void main() {
  group('ReportSubmission unit tests', () {
    test('Unicode truncation preserves emoji and never splits surrogate pairs',
        () {
      // 4001 rocket emojis (each is 1 rune, 2 UTF-16 code units -> length 8002).
      final rockets = '🚀' * 4001;
      expect(rockets.length, 8002);
      expect(rockets.runes.length, 4001);

      final res = truncateUnicode(rockets, maxReportMessageChars);
      expect(res.truncated, isTrue);
      expect(res.text.runes.length, maxReportMessageChars);
      expect(res.text, '🚀' * 4000);

      // Family emoji (ZWJ sequence: 7 runes). Ensure a boundary does not split
      // the grapheme cluster.
      final prefix = 'a' * 3998;
      final family = '👨‍👩‍👧‍👦'; // 7 runes
      final combined = '$prefix$family';
      final res2 = truncateUnicode(combined, maxReportMessageChars);
      expect(res2.truncated, isTrue);
      expect(res2.text, prefix);
      expect(res2.text.runes.length, 3998);
    });

    test(
        'client_report_id reused on identical retry and regenerated on content '
        'change; caps at 10 messages', () {
      var seq = 0;
      String nextId() => '00000000-0000-0000-0000-00000000000${++seq}';

      final target = _uuid.v4();
      final msgs = [
        for (var i = 0; i < 12; i++)
          ReportMessageItem(
            messageId: _uuid.v4(),
            senderUserId: target,
            senderName: 'Bob',
            sentAt: DateTime.utc(2026, 12, 25, 10, i),
            text: 'msg $i',
            truncated: false,
          ),
      ];

      final first = ReportSubmission.create(
        targetUserId: target,
        reason: ReportReason.spam,
        comment: '  hello  ',
        messages: msgs,
        idGenerator: nextId,
      );
      expect(first.clientReportId, '00000000-0000-0000-0000-000000000001');
      expect(first.messages.length, 10);
      expect((first.body['messages'] as List).length, 10);
      expect(first.body['comment'], 'hello');

      // Same content -> exact same submission & client_report_id.
      final retry = ReportSubmission.create(
        targetUserId: target,
        reason: ReportReason.spam,
        comment: 'hello',
        messages: msgs,
        previous: first,
        idGenerator: nextId,
      );
      expect(identical(retry, first), isTrue);
      expect(retry.clientReportId, first.clientReportId);

      // Changed comment -> new client_report_id.
      final edited = ReportSubmission.create(
        targetUserId: target,
        reason: ReportReason.spam,
        comment: 'hello edited',
        messages: msgs,
        previous: first,
        idGenerator: nextId,
      );
      expect(edited.clientReportId, '00000000-0000-0000-0000-000000000002');
      expect(edited.body['comment'], 'hello edited');
    });
  });

  group('ReportScreen & Block UI widget tests', () {
    testWidgets(
        'ReportScreen: preview matches request body, retry reuses id, edit '
        'changes id, errors preserve input, and offers block after send',
        (tester) async {
      final aliceId = _uuid.v4();
      final bobId = _uuid.v4();
      final convId = Conversation.directId(bobId);
      final longMsgId = _uuid.v4();
      final longText = '😀' * 4005;
      final initialMsg = ChatMessage(
        seq: 1,
        id: longMsgId,
        conversationId: convId,
        senderUserId: bobId,
        outgoing: false,
        body: longText,
        sentAt: DateTime.utc(2026, 12, 25, 9, 30),
        status: MessageStatus.received,
      );

      final posted = <Map<String, dynamic>>[];
      var mode = 'network';
      final blockedController = StreamController<List<BlockedUser>>.broadcast();
      addTearDown(blockedController.close);
      var blockedOnServer = false;

      final m = _FakeMessenger(
        userId: aliceId,
        repo: _FakeRepo(reportable: [initialMsg]),
        onSubmitReport: (submission) async {
          posted.add(Map<String, dynamic>.from(submission.body));
          switch (mode) {
            case 'network':
              throw NetworkException('offline');
            case 'rate_limited':
              throw ApiException(429, 'rate_limited');
            case 'not_a_contact':
              throw ApiException(403, 'not_a_contact');
            case 'group_not_found':
              throw ApiException(404, 'group_not_found');
            default:
              return ReportResult(
                reportId: 42,
                status: 'open',
                createdAt: DateTime.utc(2026, 12, 25, 10),
              );
          }
        },
        onBlock: (uid) async {
          blockedOnServer = true;
          final b = BlockedUser(
            userId: uid,
            displayName: 'Bob',
            blockedAt: DateTime.utc(2026, 12, 25, 10, 1),
          );
          blockedController.add([b]);
          return b;
        },
      );

      await tester.pumpWidget(_wrap(
        ReportScreen(
          targetUserId: bobId,
          targetUserName: 'Bob',
          conversationId: convId,
          initialMessage: initialMsg,
        ),
        overrides: [
          messengerProvider.overrideWith((ref) async => m),
          blockedUsersProvider.overrideWith((ref) async* {
            yield const [];
            yield* blockedController.stream;
          }),
        ],
      ));
      await tester.pumpAndSettle();

      // Select Harassment and enter comment.
      await tester.tap(find.text('Harassment or abuse'));
      await tester.enterText(find.byType(TextField), 'abusive spam');
      await tester.pumpAndSettle();

      final listScrollable = find.byType(Scrollable).first;

      // Scroll to Review report button.
      await tester.scrollUntilVisible(
        find.text('Review report'),
        200,
        scrollable: listScrollable,
      );
      await tester.tap(find.text('Review report'));
      await tester.pumpAndSettle();

      // Preview starts at the top and shows comment and reason.
      expect(find.text('abusive spam'), findsOneWidget);
      expect(find.text('Harassment or abuse'), findsOneWidget);

      // Jump to bottom of preview to see the truncated notice & submit button.
      final previewScroll =
          tester.state<ScrollableState>(find.byType(Scrollable).first);
      previewScroll.position.jumpTo(previewScroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('Truncated to 4000 characters'), findsOneWidget);

      // 1. Network failure -> error shown, input preserved.
      await tester.tap(find.text('Send report'));
      await tester.pumpAndSettle();
      expect(posted.length, 1);
      final id1 = posted[0]['client_report_id'] as String;
      expect(posted[0]['reason'], 'harassment');
      expect(posted[0]['comment'], 'abusive spam');
      expect(((posted[0]['messages'] as List).single as Map)['text'],
          '😀' * 4000);

      // 2. Retry after network failure -> exact same client_report_id, rate_limited error.
      mode = 'rate_limited';
      await tester.tap(find.text('Send report'));
      await tester.pumpAndSettle();
      expect(posted.length, 2);
      expect(posted[1]['client_report_id'], id1);
      expect(
          find.text('Daily report limit reached. Please try again tomorrow.'),
          findsOneWidget);

      // 3. not_a_contact error.
      mode = 'not_a_contact';
      await tester.tap(find.text('Send report'));
      await tester.pumpAndSettle();
      expect(find.text('This user is not in your contacts or shared groups.'),
          findsOneWidget);

      // 4. group_not_found error.
      mode = 'group_not_found';
      await tester.tap(find.text('Send report'));
      await tester.pumpAndSettle();
      expect(find.text('Group not found.'), findsOneWidget);

      // 5. Go back, edit comment -> new client_report_id, succeeds!
      previewScroll.position.jumpTo(previewScroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'updated comment');
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Review report'),
        200,
        scrollable: listScrollable,
      );
      await tester.tap(find.text('Review report'));
      await tester.pumpAndSettle();
      final previewScroll2 =
          tester.state<ScrollableState>(find.byType(Scrollable).first);
      previewScroll2.position.jumpTo(previewScroll2.position.maxScrollExtent);
      await tester.pumpAndSettle();
      mode = 'ok';
      await tester.tap(find.text('Send report'));
      await tester.pumpAndSettle();

      expect(posted.last['client_report_id'], isNot(id1));
      expect(posted.last['comment'], 'updated comment');
      expect(find.text('Report sent'), findsWidgets);
      expect(find.text('Block Bob as well?'), findsOneWidget);

      // Accept offer to block Bob.
      await tester.tap(find.text('Block'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Block'));
      await tester.pumpAndSettle();
      expect(blockedOnServer, isTrue);
    });

    testWidgets(
        'ChatScreen hides key banner and input when blocked, shows unblock '
        'banner, and restores them after unblock; long-press opens Report',
        (tester) async {
      final aliceId = _uuid.v4();
      final bobId = _uuid.v4();
      final convId = Conversation.directId(bobId);
      final k1 = Uint8List.fromList(List.filled(33, 1));
      final k2 = Uint8List.fromList(List.filled(33, 2));
      final bob = Contact(
        userId: bobId,
        displayName: 'Bob',
        deviceId: 'dev-bob',
        identityKey: k2,
        verifiedKey: k1,
      );
      final msg = ChatMessage(
        seq: 1,
        id: _uuid.v4(),
        conversationId: convId,
        senderUserId: bobId,
        outgoing: false,
        body: 'old message',
        sentAt: DateTime.utc(2026, 12, 25, 9),
        status: MessageStatus.received,
      );
      final conv = Conversation(
        id: convId,
        kind: ConversationKind.direct,
        peerUserId: bobId,
        lastMessageId: msg.id,
      );

      final summaryCtrl = StreamController<ChatSummary?>.broadcast();
      final blockedCtrl = StreamController<List<BlockedUser>>.broadcast();
      addTearDown(() async {
        await summaryCtrl.close();
        await blockedCtrl.close();
      });

      final m = _FakeMessenger(
        userId: aliceId,
        repo: _FakeRepo(reportable: [msg]),
        onUnblock: (_) async {
          blockedCtrl.add(const []);
          summaryCtrl.add(ChatSummary(conv, bob, msg, isBlocked: false));
        },
      );

      await tester.pumpWidget(_wrap(
        ChatScreen.direct(bobId),
        overrides: [
          messengerProvider.overrideWith((ref) async => m),
          appLifecycleProvider.overrideWith(_FixedLifecycle.new),
          readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
          conversationProvider(convId).overrideWith((ref) async* {
            yield ChatSummary(conv, bob, msg, isBlocked: true);
            yield* summaryCtrl.stream;
          }),
          blockedUsersProvider.overrideWith((ref) async* {
            yield [
              BlockedUser(
                userId: bobId,
                displayName: 'Bob',
                blockedAt: DateTime.utc(2026, 12, 25, 9),
              ),
            ];
            yield* blockedCtrl.stream;
          }),
          messagesProvider(convId)
              .overrideWith(() => _FixedHistory(convId, [msg])),
        ],
      ));
      await tester.pumpAndSettle();

      // History visible, blocked banner shown, key banner hidden, input hidden.
      expect(find.text('old message'), findsOneWidget);
      expect(find.text('You blocked this person'), findsOneWidget);
      expect(find.byType(MaterialBanner), findsNothing);
      expect(find.byType(TextField), findsNothing);

      // Long-press incoming message shows Report sheet.
      await tester.longPress(find.text('old message'));
      await tester.pumpAndSettle();
      expect(find.text('Report'), findsOneWidget);
      Navigator.of(tester.element(find.text('Report'))).pop();
      await tester.pumpAndSettle();

      // Unblock from banner -> key banner and input return!
      await tester.tap(find.text('Unblock'));
      await tester.pumpAndSettle();
      expect(find.text('You blocked this person'), findsNothing);
      expect(find.byType(MaterialBanner), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
    });

    testWidgets(
        'ContactScreen hides Block/Report for deleted contact; '
        'BlockedUsersScreen shows server display name and unblocks; '
        'ChatsScreen shows Blocked label', (tester) async {
      final aliceId = _uuid.v4();
      final bobId = _uuid.v4();
      final nonContactId = _uuid.v4();
      final convId = Conversation.directId(bobId);
      final conv = Conversation(
        id: convId,
        kind: ConversationKind.direct,
        peerUserId: bobId,
      );
      final bobActive = Contact(
        userId: bobId,
        displayName: 'Bob',
        deviceId: 'dev-bob',
        identityKey: null,
        verifiedKey: null,
      );
      final bobDeleted = Contact(
        userId: bobId,
        displayName: 'Bob',
        deviceId: null,
        identityKey: null,
        verifiedKey: null,
        deletedAt: DateTime.utc(2026, 12, 25, 8),
      );

      final blockedCtrl = StreamController<List<BlockedUser>>.broadcast();
      addTearDown(blockedCtrl.close);
      final initialBlocked = [
        BlockedUser(
          userId: nonContactId,
          displayName: 'Stranger Name',
          blockedAt: DateTime.utc(2026, 12, 25, 9, 5),
        ),
        BlockedUser(
          userId: bobId,
          displayName: 'Bob',
          blockedAt: DateTime.utc(2026, 12, 25, 9),
        ),
      ];

      final m = _FakeMessenger(
        userId: aliceId,
        repo: _FakeRepo(),
        onUnblock: (uid) async {
          blockedCtrl.add(
              initialBlocked.where((b) => b.userId != uid).toList());
        },
      );

      // ChatsScreen shows "Blocked" for Bob.
      await tester.pumpWidget(_wrap(
        const ChatsScreen(),
        overrides: [
          messengerProvider.overrideWith((ref) async => m),
          groupInvitesProvider.overrideWith((ref) => Stream.value(const [])),
          chatsProvider.overrideWith((ref) =>
              Stream.value([ChatSummary(conv, bobActive, null, isBlocked: true)])),
        ],
      ));
      await tester.pumpAndSettle();
      expect(find.text('Blocked'), findsOneWidget);

      // BlockedUsersScreen shows non-contact's server display name and unblocks.
      await tester.pumpWidget(_wrap(
        const BlockedUsersScreen(),
        overrides: [
          messengerProvider.overrideWith((ref) async => m),
          blockedUsersProvider.overrideWith((ref) async* {
            yield initialBlocked;
            yield* blockedCtrl.stream;
          }),
        ],
      ));
      await tester.pumpAndSettle();
      expect(find.text('Stranger Name'), findsOneWidget);
      await tester.tap(find.text('Unblock').first);
      await tester.pumpAndSettle();
      expect(find.text('Stranger Name'), findsNothing);

      // Deleted contact -> ContactScreen hides Block and Report.
      await tester.pumpWidget(_wrap(
        ContactScreen(peerUserId: bobId),
        overrides: [
          messengerProvider.overrideWith((ref) async => m),
          blockedUsersProvider.overrideWith((ref) => Stream.value(const [])),
          conversationProvider(convId).overrideWith(
              (ref) => Stream.value(ChatSummary(conv, bobDeleted, null))),
        ],
      ));
      await tester.pumpAndSettle();
      expect(find.text('Block'), findsNothing);
      expect(find.text('Unblock'), findsNothing);
      expect(find.text('Report'), findsNothing);
    });
  });

  group('account_suspended handling across auth & delete screens', () {
    const suspendedMsg =
        'This account has been suspended for violating the rules. '
        'You cannot sign in or register with this email.';

    testWidgets('WelcomeScreen shows suspended message and keeps local data',
        (tester) async {
      final kv = MemoryStore();
      await kv.write('db.key.u1', 'keep-this-key');
      final api = _apiWith(MockClient((req) async {
        if (req.url.path == '/v1/passkeys/login/options') {
          return http.Response(
              jsonEncode({'ceremony_id': _uuid.v4(), 'options': {}}), 200);
        }
        if (req.url.path == '/v1/passkeys/login/finish') {
          return http.Response(
              '{"error":{"code":"account_suspended","message":"suspended"}}',
              403);
        }
        return http.Response('{"error":{"code":"not_found"}}', 404);
      }));

      await tester.pumpWidget(_wrap(
        const WelcomeScreen(),
        overrides: [
          keyValueStoreProvider.overrideWithValue(kv),
          apiClientProvider.overrideWithValue(api),
          passkeyGatewayProvider.overrideWithValue(_FakePasskeys()),
        ],
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Sign in with passkey'));
      await tester.pumpAndSettle();

      expect(find.text(suspendedMsg), findsOneWidget);
      // Local data untouched; no passkey help shown.
      expect(await kv.read('db.key.u1'), 'keep-this-key');
      expect(find.byKey(const ValueKey('passkey-help')), findsNothing);
    });

    testWidgets(
        'SignupScreen shows suspended message on code verify and on register',
        (tester) async {
      var failAt = 'verify';
      final api = _apiWith(MockClient((req) async {
        if (req.url.path == '/v1/signup/email/start') {
          return http.Response(
              jsonEncode({
                'attempt_id': _uuid.v4(),
                'expires_at': '2026-12-25T12:00:00Z',
              }),
              200);
        }
        if (req.url.path == '/v1/signup/email/verify') {
          if (failAt == 'verify') {
            return http.Response(
                '{"error":{"code":"account_suspended","message":"suspended"}}',
                403);
          }
          return http.Response(
              jsonEncode({
                'registration_token': 'reg-tok',
                'expires_at': '2026-12-25T12:00:00Z',
                'email_in_use': false,
              }),
              200);
        }
        if (req.url.path == '/v1/passkeys/register/options') {
          return http.Response(
              '{"error":{"code":"account_suspended","message":"suspended"}}',
              403);
        }
        return http.Response('{"error":{"code":"not_found"}}', 404);
      }));

      await tester.pumpWidget(_wrap(
        const SignupScreen(),
        overrides: [
          keyValueStoreProvider.overrideWithValue(MemoryStore()),
          apiClientProvider.overrideWithValue(api),
          passkeyGatewayProvider.overrideWithValue(_FakePasskeys()),
        ],
      ));
      await tester.pumpAndSettle();

      // Step 1: email
      await tester.enterText(find.byType(TextField), 'user@example.com');
      await tester.tap(find.text('Get code'));
      await tester.pumpAndSettle();

      // Step 2: verify returns account_suspended.
      await tester.enterText(find.byType(TextField), '123456');
      await tester.pumpAndSettle();
      expect(find.text(suspendedMsg), findsOneWidget);

      // Now let verify succeed, fail at register/options with account_suspended.
      failAt = 'register';
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Alice');
      await tester.tap(find.text('Create passkey'));
      await tester.pumpAndSettle();
      expect(find.text(suspendedMsg), findsOneWidget);
    });

    testWidgets(
        'DeleteAccountScreen shows suspended message and does NOT wipe data',
        (tester) async {
      final kv = MemoryStore();
      final uid = _uuid.v4();
      final did = _uuid.v4();
      await kv.write('db.key.$uid', 'must-stay-intact');
      final session = _session(uid, did);
      final authStore = AuthStore(kv);
      await authStore.saveSession(session);
      await authStore.saveDevice(DeviceCredentials(uid, did, 'dev-secret'));

      final api = _apiWith(
        MockClient((req) async {
          if (req.url.path == '/v1/passkeys/login/options') {
            return http.Response(
                jsonEncode({'ceremony_id': _uuid.v4(), 'options': {}}), 200);
          }
          if (req.url.path == '/v1/passkeys/login/finish') {
            return http.Response(
                '{"error":{"code":"account_suspended","message":"suspended"}}',
                403);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
        tokens: session,
      );

      await tester.pumpWidget(_wrap(
        const DeleteAccountScreen(),
        overrides: [
          keyValueStoreProvider.overrideWithValue(kv),
          apiClientProvider.overrideWithValue(api),
          passkeyGatewayProvider.overrideWithValue(_FakePasskeys()),
        ],
      ));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(find.byType(FilledButton), 200);
      await tester.tap(find.byType(FilledButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();

      expect(find.text(suspendedMsg), findsOneWidget);
      // Local data and pending_deletion marker must NOT be wiped!
      expect(await kv.read('db.key.$uid'), 'must-stay-intact');
      expect(await authStore.loadPendingDeletion(), isNull);
    });

    testWidgets(
        'DeviceConflictScreen shows suspended message on fresh passkey login',
        (tester) async {
      final kv = MemoryStore();
      final uid = _uuid.v4();
      // Pre-generate pending keys so replaceDevice() does not spin while
      // generating 100 Kyber prekeys during FakeAsync pumpAndSettle.
      await tester.runAsync(() => DeviceKeyStore(kv, uid).pendingOrGenerate());
      final session = _session(uid, _uuid.v4());
      await AuthStore(kv).saveSession(session);
      final api = _apiWith(
        MockClient((req) async {
          if (req.url.path == '/v1/devices/replace') {
            return http.Response(
                '{"error":{"code":"fresh_auth_required","message":"stale"}}',
                403);
          }
          if (req.url.path == '/v1/passkeys/login/options') {
            return http.Response(
                jsonEncode({'ceremony_id': _uuid.v4(), 'options': {}}), 200);
          }
          if (req.url.path == '/v1/passkeys/login/finish') {
            return http.Response(
                '{"error":{"code":"account_suspended","message":"suspended"}}',
                403);
          }
          return http.Response('{"error":{"code":"not_found"}}', 404);
        }),
        tokens: session,
      );

      await tester.pumpWidget(_wrap(
        const DeviceConflictScreen(),
        overrides: [
          keyValueStoreProvider.overrideWithValue(kv),
          apiClientProvider.overrideWithValue(api),
          passkeyGatewayProvider.overrideWithValue(_FakePasskeys()),
        ],
      ));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
          find.text('Move account to this phone'), 200);
      await tester.tap(find.text('Move account to this phone'));
      await tester.pumpAndSettle();
      expect(find.text(suspendedMsg), findsOneWidget);
    });
  });
}
