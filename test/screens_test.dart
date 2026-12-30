import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/l10n/strings_en.dart';
import 'package:messenger/storage/app_db.dart';
import 'package:messenger/ui/chat_screen.dart';
import 'package:messenger/ui/chats_screen.dart';
import 'package:messenger/ui/contact_screen.dart';

class _FakeMessenger implements Messenger {
  final redeemed = <String>[];
  final reads = <String>[];
  final sentAgain = <String>[];
  final confirmed = <String>[];

  @override
  Future<void> sendAgain(String peer) async => sentAgain.add(peer);

  @override
  Future<bool> confirmKeyChange(String peer,
      {required Contact seen, bool verify = false}) async {
    confirmed.add(peer);
    return true;
  }

  final rejected = <String>[];
  final verified = <String>[];

  @override
  Future<bool> rejectKeyChange(String peer, {required Contact seen}) async {
    rejected.add(peer);
    return true;
  }

  @override
  Future<bool> verifyContact(String peer, {required Contact seen}) async {
    verified.add(peer);
    return true;
  }

  @override
  SafetyNumber? safetyNumber(Contact c) => SafetyNumber(
      digits: List.generate(12, (i) => '${i}0000'.substring(0, 5)).join(),
      scannable: Uint8List.fromList([1, 2, 3]));

  @override
  Future<Contact> redeemInvite(String token) async {
    redeemed.add(token);
    return _contact('carol', 'Carol');
  }

  @override
  Future<void> markRead(String peer) async => reads.add(peer);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Contact _contact(String id, String name, {bool keyChanged = false}) => Contact(
      userId: id,
      displayName: name,
      deviceId: 'dev-$id',
      identityKey: Uint8List.fromList([1]),
      verifiedKey: Uint8List.fromList([keyChanged ? 2 : 1]),
    );

ChatMessage _msg(String conv, int seq,
        {bool outgoing = false, String? body, String? sender}) =>
    ChatMessage(
      seq: seq,
      id: 'm$seq',
      conversationId: conv,
      senderUserId: outgoing ? null : sender,
      outgoing: outgoing,
      body: body ?? 'message $seq',
      sentAt: DateTime.now(),
      status: outgoing ? MessageStatus.sent : MessageStatus.received,
    );

ChatSummary _chat(String peer, String name,
        {int unread = 0, ChatMessage? last, bool keyChanged = false}) =>
    ChatSummary(
      Conversation(
          id: Conversation.directId(peer),
          kind: ConversationKind.direct,
          peerUserId: peer,
          unreadCount: unread,
          lastMessageId: last?.id),
      _contact(peer, name, keyChanged: keyChanged),
      last,
    );

class _FixedHistory extends MessageHistory {
  _FixedHistory(super.conversationId, this._items);
  final List<ChatMessage> _items;

  @override
  Future<List<ChatMessage>> build() async => _items;
}

/// [count] messages, served in pages like [MessageHistory] does.
class _PagedHistory extends MessageHistory {
  _PagedHistory(super.conversationId, this.count);
  final int count;
  int pagesLoaded = 0;
  var _more = true;

  List<ChatMessage> _page(int from) => [
        for (var seq = from; seq > from - MessageHistory.pageSize && seq > 0; seq--)
          _msg(conversationId, seq),
      ];

  @override
  bool get hasMore => _more;

  @override
  Future<List<ChatMessage>> build() async {
    pagesLoaded = 1;
    return _page(count);
  }

  @override
  Future<void> loadMore() async {
    if (!_more) return;
    final list = state.value!;
    final next = _page(list.last.seq! - 1);
    pagesLoaded++;
    _more = next.length == MessageHistory.pageSize && next.last.seq! > 1;
    state = AsyncData([...list, ...next]);
  }
}

Widget _app(List<Override> overrides, Widget home) => ProviderScope(
      overrides: overrides,
      child: MaterialApp(
        localizationsDelegates: S.delegates,
        supportedLocales: S.supportedLocales,
        home: home,
      ),
    );

void main() {
  late _FakeMessenger messenger;

  setUp(() => messenger = _FakeMessenger());

  List<Override> chatOverrides(String conv, ChatSummary? chat,
          MessageHistory Function() history) =>
      [
        conversationProvider(conv).overrideWith((ref) => Stream.value(chat)),
        messagesProvider(conv).overrideWith(history),
      ];

  group('chat list', () {
    testWidgets('shows chats in order with preview, time, unread count and '
        'key warning; opens a chat', (tester) async {
      final bobConv = Conversation.directId('bob');
      final chats = [
        _chat('bob', 'Bob Builder',
            unread: 3, last: _msg(bobConv, 9, body: 'see you', sender: 'bob')),
        _chat('alice', 'Alice',
            last: _msg(Conversation.directId('alice'), 5,
                outgoing: true, body: 'thanks')),
        _chat('eve', 'Eve', keyChanged: true),
      ];
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith((ref) async => messenger),
        chatsProvider.overrideWith((ref) => Stream.value(chats)),
        readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
        ...chatOverrides(bobConv, chats.first,
            () => _PagedHistory(bobConv, 3)),
      ], const ChatsScreen()));
      await tester.pump();
      await tester.pump();

      final titles = tester
          .widgetList<ListTile>(find.byType(ListTile))
          .map((t) => ((t.title! as Text).data))
          .toList();
      expect(titles, ['Bob Builder', 'Alice', 'Eve']);
      expect(find.text('see you'), findsOneWidget);
      expect(find.text('You: thanks'), findsOneWidget);
      expect(find.text('3'), findsOneWidget); // unread badge
      expect(find.text('BB'), findsOneWidget); // initials
      expect(find.byIcon(Icons.gpp_maybe_outlined), findsOneWidget);

      await tester.tap(find.text('Bob Builder'));
      await tester.pumpAndSettle();
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.text('message 3'), findsOneWidget);
    });

    testWidgets('empty list explains how to start', (tester) async {
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith((ref) async => messenger),
        chatsProvider.overrideWith((ref) => Stream.value(const [])),
      ], const ChatsScreen()));
      await tester.pump();
      await tester.pump();
      expect(find.text(const StringsEn().chatsEmpty), findsOneWidget);
    });
  });

  testWidgets('chat: scrolling up loads older pages', (tester) async {
    final conv = Conversation.directId('bob');
    final history = _PagedHistory(conv, 120);
    await tester.pumpWidget(_app([
      messengerProvider.overrideWith((ref) async => messenger),
      readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
      ...chatOverrides(conv, _chat('bob', 'Bob'), () => history),
    ], ChatScreen(conversationId: conv)));
    await tester.pump();
    await tester.pump();
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('message 120'), findsOneWidget);
    expect(history.pagesLoaded, 1);

    // The list is reversed: dragging down moves to older messages.
    final list = find.byType(ListView);
    for (var i = 0; i < 40 && find.text('message 1').evaluate().isEmpty; i++) {
      await tester.drag(list, const Offset(0, 600));
      await tester.pump();
    }
    expect(find.text('message 1'), findsOneWidget);
    expect(history.pagesLoaded, 3);
    expect(history.hasMore, isFalse);
  });

  testWidgets('chat: marks read only while there are unread messages',
      (tester) async {
    final conv = Conversation.directId('bob');
    final chat = StreamController<ChatSummary>();
    addTearDown(() => unawaited(chat.close()));
    await tester.pumpWidget(_app([
      messengerProvider.overrideWith((ref) async => messenger),
      readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
      conversationProvider(conv).overrideWith((ref) => chat.stream),
      messagesProvider(conv).overrideWith(() => _PagedHistory(conv, 2)),
    ], ChatScreen(conversationId: conv)));
    chat.add(_chat('bob', 'Bob'));
    await tester.pump();
    await tester.pump();
    expect(messenger.reads, isEmpty);
    chat.add(_chat('bob', 'Bob', unread: 1));
    await tester.pump();
    await tester.pump();
    expect(messenger.reads, ['bob']);
  });

  group('add contact', () {
    List<Override> overrides() => [
          messengerProvider.overrideWith((ref) async => messenger),
          chatsProvider.overrideWith((ref) => Stream.value(const [])),
          readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
          ...chatOverrides(Conversation.directId('carol'),
              _chat('carol', 'Carol'),
              () => _PagedHistory(Conversation.directId('carol'), 0)),
        ];

    testWidgets('an invalid code is explained, nothing is redeemed',
        (tester) async {
      await tester.pumpWidget(_app(overrides(), const ChatsScreen()));
      await tester.pump();
      await tester.tap(find.byTooltip('Add contact'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'hello');
      await tester.ensureVisible(find.text('Add'));
      await tester.tap(find.text('Add'));
      await tester.pump();
      expect(find.text('This does not look like an invite.'), findsOneWidget);
      expect(messenger.redeemed, isEmpty);
    });

    testWidgets('a pasted invite adds the contact and opens the chat',
        (tester) async {
      await tester.pumpWidget(_app(overrides(), const ChatsScreen()));
      await tester.pump();
      await tester.tap(find.byTooltip('Add contact'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField),
          'Join me: msgr:abcdefghijklmnop_1234 (expires tomorrow)');
      await tester.ensureVisible(find.text('Add'));
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      expect(messenger.redeemed, ['abcdefghijklmnop_1234']);
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.text('Carol'), findsOneWidget);
      expect(find.text('No messages yet. Say hello!'), findsOneWidget);
    });
  });

  group('held messages and device conflicts (Ф-29)', () {
    const conv = 'direct:bob';
    ChatMessage held(int seq, MessageStatus status) =>
        _msg(conv, seq, outgoing: true).withStatus(status);

    testWidgets('a message held for lack of a device offers "Send again"; one '
        'waiting for a key confirmation does not', (tester) async {
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith((ref) async => messenger),
        readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
        ...chatOverrides(conv, _chat('bob', 'Bob'),
            () => _FixedHistory(conv, [held(1, MessageStatus.unreachable)])),
      ], ChatScreen(conversationId: conv)));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      await tester.tap(find.text(const StringsEn().sendAgain));
      await tester.pumpAndSettle();
      expect(messenger.sentAgain, ['bob']);
    });

    testWidgets('blocked with a changed key: banner, no "Send again"',
        (tester) async {
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith((ref) async => messenger),
        readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
        ...chatOverrides(conv, _chat('bob', 'Bob', keyChanged: true),
            () => _FixedHistory(conv, [held(1, MessageStatus.blocked)])),
      ], ChatScreen(conversationId: conv)));
      await tester.pumpAndSettle();
      expect(find.text(const StringsEn().sendAgain), findsNothing);
      expect(find.text(const StringsEn().confirmNewKey), findsOneWidget);
    });

    testWidgets('a device conflict shows its banner; trusting the device needs '
        'a second confirmation', (tester) async {
      final conflict = ChatSummary(
        const Conversation(
            id: conv, kind: ConversationKind.direct, peerUserId: 'bob'),
        Contact(
          userId: 'bob',
          displayName: 'Bob',
          deviceId: 'dev-bob',
          identityKey: Uint8List.fromList([1]),
          verifiedKey: Uint8List.fromList([1]),
          conflictDeviceId: 'dev-x',
          conflictIdentityKey: Uint8List.fromList([2]),
        ),
        null,
      );
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith((ref) async => messenger),
        readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
        ...chatOverrides(conv, conflict,
            () => _FixedHistory(conv, [held(1, MessageStatus.blocked)])),
      ], ChatScreen(conversationId: conv)));
      await tester.pumpAndSettle();
      final s = const StringsEn();
      expect(find.text(s.deviceConflictBanner('Bob')), findsOneWidget);
      expect(find.text(s.sendAgain), findsNothing);

      // Cancelled: nothing changes.
      await tester.tap(find.text(s.trustDevice));
      await tester.pumpAndSettle();
      expect(find.text(s.trustDeviceTitle), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(messenger.confirmed, isEmpty);

      // Confirmed in the dialog.
      await tester.tap(find.text(s.trustDevice));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(
          of: find.byType(AlertDialog), matching: find.text(s.trustDevice)));
      await tester.pumpAndSettle();
      expect(messenger.confirmed, ['bob']);
    });

    testWidgets('a new unverified device: its own banner, the line for kept '
        'messages; "Don\'t trust" asks first', (tester) async {
      final chat = ChatSummary(
        const Conversation(
            id: conv, kind: ConversationKind.direct, peerUserId: 'bob'),
        Contact(
          userId: 'bob',
          displayName: 'Bob',
          deviceId: null,
          identityKey: null,
          verifiedKey: null,
          conflictDeviceId: 'dev-x',
          conflictIdentityKey: Uint8List.fromList([2]),
          conflictKind: Contact.conflictUnverified,
        ),
        null,
        deferredCount: 3,
      );
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith((ref) async => messenger),
        readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
        ...chatOverrides(conv, chat, () => _FixedHistory(conv, [])),
      ], ChatScreen(conversationId: conv)));
      await tester.pumpAndSettle();
      final s = const StringsEn();
      expect(find.text(s.deviceUnverifiedBanner('Bob')), findsOneWidget);
      expect(find.text(s.deviceConflictBanner('Bob')), findsNothing);
      expect(find.text(s.deferredNotice(3)), findsOneWidget);

      await tester.tap(find.text(s.dontTrust));
      await tester.pumpAndSettle();
      expect(find.text(s.dontTrustTitle), findsOneWidget);
      expect(messenger.rejected, isEmpty);
      await tester.tap(find.descendant(
          of: find.byType(AlertDialog), matching: find.text(s.dontTrust)));
      await tester.pumpAndSettle();
      expect(messenger.rejected, ['bob']);
    });

    testWidgets('safety number screen: code of the pending key, marking it '
        'verified asks first', (tester) async {
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith((ref) async => messenger),
        ...chatOverrides(conv, _chat('bob', 'Bob', keyChanged: true),
            () => _FixedHistory(conv, [])),
      ], const SafetyNumberScreen(peerUserId: 'bob')));
      await tester.pumpAndSettle();
      final s = const StringsEn();
      expect(find.text(s.safetyNumberPending), findsOneWidget);
      expect(find.text('00000'), findsOneWidget);
      expect(find.text('11000'), findsOneWidget);
      await tester.scrollUntilVisible(find.text(s.dontTrust), 200);
      expect(find.text(s.dontTrust), findsOneWidget);

      await tester.ensureVisible(find.text(s.markVerified));
      await tester.tap(find.text(s.markVerified));
      await tester.pumpAndSettle();
      expect(find.text(s.markVerifiedTitle), findsOneWidget);
      await tester.tap(find.descendant(
          of: find.byType(AlertDialog), matching: find.text(s.markVerified)));
      await tester.pumpAndSettle();
      expect(messenger.verified, ['bob']);
    });

    testWidgets('a key warning notice is shown in the chat', (tester) async {
      final notice = ChatMessage(
        seq: 1,
        id: 'sys:device-key:env-1',
        conversationId: conv,
        outgoing: false,
        body: ChatRepository.deviceKeyMismatchNotice,
        sentAt: DateTime.now(),
        status: MessageStatus.system,
      );
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith((ref) async => messenger),
        readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
        ...chatOverrides(
            conv, _chat('bob', 'Bob'), () => _FixedHistory(conv, [notice])),
      ], ChatScreen(conversationId: conv)));
      await tester.pumpAndSettle();
      expect(find.text(const StringsEn().deviceKeyMismatchNotice), findsOneWidget);
    });

    testWidgets('ChatsScreen shows friendly error on UnsupportedDbVersion',
        (tester) async {
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith(
          (ref) => Future<Messenger?>.error(
            const UnsupportedDbVersion(found: 10, expected: 1),
          ),
        ),
        groupInvitesProvider.overrideWith((ref) => Stream.value(const [])),
      ], const ChatsScreen()));
      await tester.pumpAndSettle();
      expect(
        find.text(const StringsEn().errUnsupportedDbVersion),
        findsOneWidget,
      );
    });

    testWidgets('ChatsScreen shows friendly error on DbMigrationFailed',
        (tester) async {
      await tester.pumpWidget(_app([
        messengerProvider.overrideWith(
          (ref) => Future<Messenger?>.error(
            DbMigrationFailed(
              fromVersion: 1,
              toVersion: 2,
              failedVersion: 2,
              cause: StateError('disk full'),
            ),
          ),
        ),
        groupInvitesProvider.overrideWith((ref) => Stream.value(const [])),
      ], const ChatsScreen()));
      await tester.pumpAndSettle();
      expect(
        find.text(const StringsEn().errDbMigrationFailed),
        findsOneWidget,
      );
    });
  });
}
