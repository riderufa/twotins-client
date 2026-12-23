import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/lifecycle.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/ui/chat_screen.dart';

class _FakeMessenger implements Messenger {
  final reads = <String>[];

  @override
  Future<void> markRead(String peer) async => reads.add(peer);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _conv = 'direct:bob';

ChatMessage _incoming(String id, int seq) => ChatMessage(
      seq: seq,
      id: id,
      conversationId: _conv,
      senderUserId: 'bob',
      outgoing: false,
      body: id,
      sentAt: DateTime(2026, 12, 14, 12),
      status: MessageStatus.received,
    );

/// The chat as the repository would report it: [unread] unread messages.
ChatSummary _chat(int unread) => ChatSummary(
      Conversation(
          id: _conv,
          kind: ConversationKind.direct,
          peerUserId: 'bob',
          unreadCount: unread),
      const Contact(
          userId: 'bob',
          displayName: 'Bob',
          deviceId: 'dev-bob',
          identityKey: null,
          verifiedKey: null),
      null,
    );

/// History driven by the test instead of the database.
class _FakeHistory extends MessageHistory {
  _FakeHistory() : super(_conv);

  @override
  Future<List<ChatMessage>> build() async => const [];

  void put(List<ChatMessage> list) => state = AsyncData(list);
}

/// Ф-22: read receipts only for messages the user can see — the app on
/// screen (resumed) and the chat on top of the navigator. Uses the real
/// [appLifecycleProvider] observer, driven through the test binding.
void main() {
  late _FakeMessenger messenger;
  late StreamController<ChatSummary> chat;
  late _FakeHistory history;

  setUp(() {
    messenger = _FakeMessenger();
    chat = StreamController<ChatSummary>();
    history = _FakeHistory();
  });
  // Not awaited: a stream nobody listened to never reports done.
  tearDown(() => unawaited(chat.close()));

  Future<void> openChat(WidgetTester tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        messengerProvider.overrideWith((ref) async => messenger),
        messagesProvider(_conv).overrideWith(() => history),
        conversationProvider(_conv).overrideWith((ref) => chat.stream),
        readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
      ],
      child: MaterialApp(
        localizationsDelegates: S.delegates,
        supportedLocales: S.supportedLocales,
        home: const ChatScreen(conversationId: _conv),
      ),
    ));
    await tester.pump();
  }

  /// A message arrives: the history shows it and the chat counts it unread.
  void arrive(List<ChatMessage> list) {
    history.put(list);
    chat.add(_chat(list.length));
  }

  void lifecycle(WidgetTester tester, AppLifecycleState s) =>
      tester.binding.handleAppLifecycleStateChanged(s);

  tearDown(() {
    // Leave the binding on screen for the next test.
    TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  testWidgets('on screen: a new message in the open chat is marked read',
      (tester) async {
    await openChat(tester);
    arrive([_incoming('m1', 1)]);
    await tester.pump();
    await tester.pump();
    expect(messenger.reads, ['bob']);
  });

  testWidgets('in the background nothing is marked; back on screen it is',
      (tester) async {
    await openChat(tester);
    chat.add(_chat(0));
    await tester.pump();

    // Inactive still draws frames (a system dialog on top, the app
    // switcher), so the screen rebuilds for the new message.
    lifecycle(tester, AppLifecycleState.inactive);
    arrive([_incoming('m1', 1)]);
    await tester.pump();
    await tester.pump();
    expect(find.text('m1'), findsOneWidget); // rebuilt…
    expect(messenger.reads, isEmpty); // …but not marked

    lifecycle(tester, AppLifecycleState.hidden);
    lifecycle(tester, AppLifecycleState.paused);
    arrive([_incoming('m2', 2), _incoming('m1', 1)]);
    await tester.pump();
    await tester.pump();
    expect(messenger.reads, isEmpty);

    lifecycle(tester, AppLifecycleState.hidden);
    lifecycle(tester, AppLifecycleState.inactive);
    lifecycle(tester, AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect(messenger.reads, ['bob']);
  });

  testWidgets('chat not on top of the navigator: not marked until it is again',
      (tester) async {
    await openChat(tester);
    chat.add(_chat(0));
    await tester.pump();

    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(nav.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('settings')))));
    await tester.pumpAndSettle();
    arrive([_incoming('m1', 1)]);
    await tester.pump();
    await tester.pump();
    expect(messenger.reads, isEmpty);

    nav.pop();
    await tester.pumpAndSettle();
    expect(messenger.reads, contains('bob'));
  });

  testWidgets('a dialog over the chat: the chat still rebuilds but is not '
      'marked until the dialog is closed', (tester) async {
    await openChat(tester);
    chat.add(_chat(0));
    await tester.pump();

    final nav = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(showDialog<void>(
        context: nav.context,
        builder: (_) => const AlertDialog(content: Text('dialog'))));
    await tester.pumpAndSettle();
    arrive([_incoming('m1', 1)]);
    await tester.pump();
    await tester.pump();
    expect(find.text('m1'), findsOneWidget); // visible under the barrier…
    expect(messenger.reads, isEmpty); // …but the chat is not the top route

    nav.pop();
    await tester.pumpAndSettle();
    expect(messenger.reads, contains('bob'));
  });

  test('shouldMarkRead: only resumed, on top and with unread messages', () {
    for (final s in AppLifecycleState.values) {
      expect(
          shouldMarkRead(lifecycle: s, routeIsCurrent: true, hasUnread: true),
          s == AppLifecycleState.resumed,
          reason: '$s');
    }
    expect(
        shouldMarkRead(
            lifecycle: AppLifecycleState.resumed,
            routeIsCurrent: false,
            hasUnread: true),
        isFalse);
    expect(
        shouldMarkRead(
            lifecycle: AppLifecycleState.resumed,
            routeIsCurrent: true,
            hasUnread: false),
        isFalse);
  });
}
