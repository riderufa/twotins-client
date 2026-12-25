import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/lifecycle.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/l10n/strings_en.dart';
import 'package:messenger/main.dart' show AuthGate;
import 'package:messenger/ui/chat_screen.dart';
import 'package:messenger/ui/chats_screen.dart';
import 'package:messenger/ui/contact_screen.dart';
import 'package:messenger/ui/delete_account_screen.dart';
import 'package:messenger/ui/device_screens.dart';
import 'package:messenger/ui/settings_screen.dart';
import 'package:messenger/ui/welcome_screen.dart';

class _StubAuthController extends AuthController {
  _StubAuthController(this._initial, {this.onDelete});
  final AuthState _initial;
  final Future<bool> Function()? onDelete;
  int deleteCalls = 0;
  int reconcileCalls = 0;

  @override
  AuthState build() => _initial;

  @override
  Future<void> reconcilePendingDeletion() async {
    reconcileCalls++;
  }

  @override
  Future<bool> deleteAccount() async {
    deleteCalls++;
    if (onDelete != null) return onDelete!();
    state = const AuthState(
      AuthStage.signedOut,
      signedOutReason: SignedOutReason.accountDeleted,
    );
    return true;
  }
}

class _FakeMessenger implements Messenger {
  @override
  Future<void> markRead(String peer) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _app(Widget home, {List<Override> overrides = const []}) =>
    ProviderScope(
      overrides: overrides,
      child: MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: S.delegates,
        supportedLocales: S.supportedLocales,
        home: home,
      ),
    );

void main() {
  const s = StringsEn();

  testWidgets('SettingsScreen shows Delete account last in error color and '
      'opens DeleteAccountScreen', (tester) async {
    final stub = _StubAuthController(
      const AuthState(AuthStage.ready, userId: 'u1', deviceId: 'd1'),
    );
    await tester.pumpWidget(_app(
      const SettingsScreen(),
      overrides: [
        authProvider.overrideWith(() => stub),
        readReceiptsProvider.overrideWith((_) => Stream.value(true)),
        notificationsEnabledProvider.overrideWith((_) async => true),
      ],
    ));
    await tester.pumpAndSettle();

    final deleteFinder = find.text(s.deleteAccountTitle);
    expect(deleteFinder, findsOneWidget);
    final textWidget = tester.widget<Text>(deleteFinder);
    final theme = Theme.of(tester.element(deleteFinder));
    expect(textWidget.style?.color, theme.colorScheme.error);

    await tester.tap(deleteFinder);
    await tester.pumpAndSettle();
    expect(find.byType(DeleteAccountScreen), findsOneWidget);
    expect(find.text(s.deleteAccountPermanent), findsOneWidget);
    expect(find.text(s.deleteAccountPeersKeepHistory), findsOneWidget);
    expect(find.text(s.deleteAccountGroupsTransfer), findsOneWidget);
    expect(find.text(s.deleteAccountEmailFreed), findsOneWidget);
    expect(find.text(s.deleteAccountPasskeyManual), findsOneWidget);
  });

  testWidgets('DeleteAccountScreen cancels on dialog dismiss, blocks back and '
      'double tap while busy', (tester) async {
    final gate = Completer<bool>();
    final stub = _StubAuthController(
      const AuthState(AuthStage.ready, userId: 'u1', deviceId: 'd1'),
      onDelete: () => gate.future,
    );
    await tester.pumpWidget(_app(
      const SettingsScreen(),
      overrides: [
        authProvider.overrideWith(() => stub),
        readReceiptsProvider.overrideWith((_) => Stream.value(true)),
        notificationsEnabledProvider.overrideWith((_) async => true),
      ],
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text(s.deleteAccountTitle));
    await tester.pumpAndSettle();

    // Cancel dialog -> nothing happens.
    final deleteBtn = find.widgetWithText(FilledButton, s.deleteAccountAction);
    await tester.dragUntilVisible(
      deleteBtn,
      find.byType(ListView),
      const Offset(0, -150),
    );
    await tester.tap(deleteBtn);
    await tester.pumpAndSettle();
    expect(find.text(s.deleteAccountConfirmTitle), findsOneWidget);
    await tester.tap(find.text(s.cancel));
    await tester.pumpAndSettle();
    expect(stub.deleteCalls, 0);

    // Confirm dialog -> enters busy state.
    await tester.tap(deleteBtn);
    await tester.pumpAndSettle();
    await tester.tap(find.text(s.deleteAccountConfirmAction));
    await tester.pump();
    expect(stub.deleteCalls, 1);
    expect(find.text(s.deleteAccountProgress), findsOneWidget);

    // Back navigation is blocked while busy.
    final popScope = tester.widget<PopScope>(find.byType(PopScope));
    expect(popScope.canPop, isFalse);

    // Tapping the disabled button does not start a second request.
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    expect(stub.deleteCalls, 1);

    gate.complete(true);
    await tester.pumpAndSettle();
  });

  testWidgets('DeviceConflictScreen has Delete account action', (tester) async {
    final stub = _StubAuthController(
      const AuthState(AuthStage.deviceConflict, userId: 'u1'),
    );
    await tester.pumpWidget(_app(
      const DeviceConflictScreen(),
      overrides: [authProvider.overrideWith(() => stub)],
    ));
    await tester.pumpAndSettle();

    final btn = find.text(s.deleteAccountTitle);
    expect(btn, findsOneWidget);
    await tester.ensureVisible(btn);
    await tester.pumpAndSettle();
    await tester.tap(btn);
    await tester.pumpAndSettle();
    expect(find.byType(DeleteAccountScreen), findsOneWidget);
  });

  testWidgets('AuthGate reconciles pending deletion on app resume from '
      'DeviceConflictScreen', (tester) async {
    final stub = _StubAuthController(
      const AuthState(AuthStage.deviceConflict, userId: 'u1'),
    );
    late _ManualAppLifecycle lifecycle;
    await tester.pumpWidget(_app(
      const AuthGate(),
      overrides: [
        authProvider.overrideWith(() => stub),
        appLifecycleProvider.overrideWith(() => lifecycle = _ManualAppLifecycle()),
      ],
    ));
    await tester.pumpAndSettle();
    expect(find.byType(DeviceConflictScreen), findsOneWidget);
    expect(stub.reconcileCalls, 0);

    lifecycle.set(AppLifecycleState.paused);
    await tester.pump();
    lifecycle.set(AppLifecycleState.resumed);
    await tester.pump();
    expect(stub.reconcileCalls, 1);
  });

  testWidgets('AuthGate ignores resumed while in AuthStage.starting',
      (tester) async {
    final stub = _StubAuthController(const AuthState(AuthStage.starting));
    late _ManualAppLifecycle lifecycle;
    await tester.pumpWidget(_app(
      const AuthGate(),
      overrides: [
        authProvider.overrideWith(() => stub),
        appLifecycleProvider.overrideWith(() => lifecycle = _ManualAppLifecycle()),
      ],
    ));
    await tester.pump();
    lifecycle.set(AppLifecycleState.paused);
    await tester.pump();
    lifecycle.set(AppLifecycleState.resumed);
    await tester.pump();
    expect(stub.reconcileCalls, 0);
  });

  testWidgets('WelcomeScreen shows account deleted banner with passkey hint',
      (tester) async {
    final stub = _StubAuthController(
      const AuthState(
        AuthStage.signedOut,
        signedOutReason: SignedOutReason.accountDeleted,
      ),
    );
    await tester.pumpWidget(_app(
      const WelcomeScreen(),
      overrides: [authProvider.overrideWith(() => stub)],
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('account-deleted-banner')), findsOneWidget);
    expect(find.text(s.accountDeletedTitle), findsOneWidget);
    expect(find.text(s.accountDeletedPasskeyHint), findsOneWidget);
    expect(find.text(s.sessionEnded), findsNothing);
  });

  testWidgets('ChatScreen, ChatsScreen, and ContactScreen reflect deleted peer '
      'without input bar, resend button, key banner, or safety number',
      (tester) async {
    final deletedContact = Contact(
      userId: 'bob',
      displayName: 'Bob',
      deviceId: null,
      identityKey: Uint8List.fromList([1]),
      verifiedKey: Uint8List.fromList([2]),
      deletedAt: DateTime.utc(2026, 12, 25),
    );
    final convId = Conversation.directId('bob');
    final historyMsg = ChatMessage(
      seq: 1,
      id: 'm1',
      conversationId: convId,
      senderUserId: 'bob',
      outgoing: false,
      body: 'goodbye',
      sentAt: DateTime.now(),
      status: MessageStatus.received,
    );
    final summary = ChatSummary(
      Conversation(
        id: convId,
        kind: ConversationKind.direct,
        peerUserId: 'bob',
        lastMessageId: historyMsg.id,
      ),
      deletedContact,
      historyMsg,
    );
    final overrides = <Override>[
      messengerProvider.overrideWith((_) async => _FakeMessenger()),
      chatsProvider.overrideWith((_) => Stream.value([summary])),
      conversationProvider(convId).overrideWith((_) => Stream.value(summary)),
      messagesProvider(convId).overrideWith(
        () => _FixedMessages(convId, [historyMsg]),
      ),
      readReceiptsProvider.overrideWith((_) => Stream.value(true)),
      groupInvitesProvider.overrideWith((_) => Stream.value(const [])),
    ];

    // 1. ChatsScreen shows "Account deleted" in subtitle.
    await tester.pumpWidget(_app(const ChatsScreen(), overrides: overrides));
    await tester.pumpAndSettle();
    expect(find.textContaining(s.accountDeletedLabel), findsOneWidget);

    // 2. ChatScreen keeps history, replaces input bar with "Account deleted",
    // hides key change banner.
    await tester.pumpWidget(
      _app(ChatScreen.direct('bob'), overrides: overrides),
    );
    await tester.pumpAndSettle();
    expect(find.text('goodbye'), findsOneWidget);
    expect(find.byKey(const ValueKey('account-deleted-notice')), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(MaterialBanner), findsNothing);

    // 3. ContactScreen shows "Account deleted" and hides safety number.
    await tester.pumpWidget(
      _app(const ContactScreen(peerUserId: 'bob'), overrides: overrides),
    );
    await tester.pumpAndSettle();
    expect(find.text(s.accountDeletedLabel), findsOneWidget);
    expect(find.text(s.safetyNumber), findsNothing);
  });
}

class _FixedMessages extends MessageHistory {
  _FixedMessages(super.conversationId, this._list);
  final List<ChatMessage> _list;

  @override
  Future<List<ChatMessage>> build() async => _list;
}

class _ManualAppLifecycle extends AppLifecycle {
  @override
  AppLifecycleState build() => AppLifecycleState.resumed;

  void set(AppLifecycleState next) => state = next;
}
