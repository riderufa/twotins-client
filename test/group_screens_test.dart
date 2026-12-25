import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/l10n/strings_en.dart';
import 'package:messenger/ui/chat_screen.dart';
import 'package:messenger/ui/group_info_screen.dart';
import 'package:messenger/ui/group_invites_screen.dart';

class _FakeMessenger implements Messenger {
  _FakeMessenger(this.userId);

  @override
  final String userId;

  final renamed = <(String, String)>[];

  @override
  Future<void> markGroupRead(String groupId) async {}

  @override
  Future<String> renameGroup(String groupId, String newName) async {
    renamed.add((groupId, newName));
    return 'rename-msg-1';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FixedHistory extends MessageHistory {
  _FixedHistory(super.conversationId, this._items);
  final List<ChatMessage> _items;

  @override
  Future<List<ChatMessage>> build() async => _items;
}

void main() {
  Widget wrap(Widget child, {required List<dynamic> overrides}) =>
      ProviderScope(
        overrides: overrides.cast(),
        child: MaterialApp(
          locale: const Locale('en'),
          supportedLocales: S.supportedLocales,
          localizationsDelegates: S.delegates,
          home: child,
        ),
      );

  ChatSummary groupSummary(GroupInfo g) => ChatSummary(
        Conversation(
          id: Conversation.groupConversationId(g.groupId),
          kind: ConversationKind.group,
          groupId: g.groupId,
        ),
        null,
        null,
        group: g,
      );

  testWidgets('GroupInfoScreen for owner with members shows owner actions only',
      (tester) async {
    const g = GroupInfo(
      groupId: 'g1',
      name: 'Core Team',
      version: 1,
      ownerId: 'alice',
      closed: false,
      myRole: GroupRole.owner,
      myJoinedVersion: 0,
    );
    const members = [
      GroupMember(
        groupId: 'g1',
        userId: 'alice',
        displayName: 'Alice',
        role: GroupRole.owner,
        joinedVersion: 0,
      ),
      GroupMember(
        groupId: 'g1',
        userId: 'bob',
        displayName: 'Bob',
        role: GroupRole.member,
        joinedVersion: 1,
      ),
    ];

    await tester.pumpWidget(wrap(
      const GroupInfoScreen(groupId: 'g1'),
      overrides: [
        messengerProvider.overrideWith((ref) async => _FakeMessenger('alice')),
        conversationProvider(Conversation.groupConversationId('g1'))
            .overrideWith((ref) => Stream.value(groupSummary(g))),
        groupMembersProvider('g1')
            .overrideWith((ref) => Stream.value(members)),
      ],
    ));
    await tester.pumpAndSettle();

    expect(find.text('Core Team'), findsOneWidget);
    expect(find.text('Rename group'), findsOneWidget);
    expect(find.text('Invite contacts'), findsOneWidget);
    expect(find.text('Alice'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('Owner'), findsOneWidget);
    expect(find.text('Member'), findsOneWidget);
    // Owner with other members cannot leave or close directly.
    expect(find.text('Leave group'), findsNothing);
    expect(find.text('Close group'), findsNothing);
    // Admin popup menu is shown for Bob (not for Alice).
    expect(find.byType(PopupMenuButton<String>), findsOneWidget);
  });

  testWidgets('GroupInfoScreen for sole owner shows close group',
      (tester) async {
    const g = GroupInfo(
      groupId: 'g2',
      name: 'Solo',
      version: 0,
      ownerId: 'alice',
      closed: false,
      myRole: GroupRole.owner,
      myJoinedVersion: 0,
    );
    const members = [
      GroupMember(
        groupId: 'g2',
        userId: 'alice',
        displayName: 'Alice',
        role: GroupRole.owner,
        joinedVersion: 0,
      ),
    ];

    await tester.pumpWidget(wrap(
      const GroupInfoScreen(groupId: 'g2'),
      overrides: [
        messengerProvider.overrideWith((ref) async => _FakeMessenger('alice')),
        conversationProvider(Conversation.groupConversationId('g2'))
            .overrideWith((ref) => Stream.value(groupSummary(g))),
        groupMembersProvider('g2')
            .overrideWith((ref) => Stream.value(members)),
      ],
    ));
    await tester.pumpAndSettle();

    expect(find.text('Close group'), findsOneWidget);
    expect(find.text('Leave group'), findsNothing);
  });

  testWidgets(
      'GroupInfoScreen for member shows leave group and hides owner actions',
      (tester) async {
    const g = GroupInfo(
      groupId: 'g3',
      name: 'Friends',
      version: 1,
      ownerId: 'bob',
      closed: false,
      myRole: GroupRole.member,
      myJoinedVersion: 1,
    );
    const members = [
      GroupMember(
        groupId: 'g3',
        userId: 'bob',
        displayName: 'Bob',
        role: GroupRole.owner,
        joinedVersion: 0,
      ),
      GroupMember(
        groupId: 'g3',
        userId: 'alice',
        displayName: 'Alice',
        role: GroupRole.member,
        joinedVersion: 1,
      ),
    ];

    await tester.pumpWidget(wrap(
      const GroupInfoScreen(groupId: 'g3'),
      overrides: [
        messengerProvider.overrideWith((ref) async => _FakeMessenger('alice')),
        conversationProvider(Conversation.groupConversationId('g3'))
            .overrideWith((ref) => Stream.value(groupSummary(g))),
        groupMembersProvider('g3')
            .overrideWith((ref) => Stream.value(members)),
      ],
    ));
    await tester.pumpAndSettle();

    expect(find.text('Leave group'), findsOneWidget);
    expect(find.text('Rename group'), findsNothing);
    expect(find.text('Invite contacts'), findsNothing);
    expect(find.text('Close group'), findsNothing);
    // Non-owner still sees a member menu (Block / Report) for other members,
    // without owner-only actions.
    expect(find.byType(PopupMenuButton<String>), findsOneWidget);
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    expect(find.text('Block'), findsOneWidget);
    expect(find.text('Report'), findsOneWidget);
    expect(find.text('Make owner'), findsNothing);
    expect(find.text('Remove from group'), findsNothing);
  });

  testWidgets('GroupInvitesScreen shows pending invite with accept and decline',
      (tester) async {
    final invites = [
      GroupInviteInfo(
        inviteId: 'inv-1',
        groupId: 'g-inv',
        inviterId: 'bob',
        inviterName: 'Bob',
        groupName: 'Secret Club',
        status: 'pending',
        createdAt: DateTime.utc(2026, 12, 10, 10),
      ),
    ];

    await tester.pumpWidget(wrap(
      const GroupInvitesScreen(),
      overrides: [
        messengerProvider.overrideWith((ref) async => _FakeMessenger('alice')),
        groupInvitesProvider.overrideWith((ref) => Stream.value(invites)),
      ],
    ));
    await tester.pumpAndSettle();

    expect(find.text('Secret Club'), findsOneWidget);
    expect(find.text('Invited by Bob'), findsOneWidget);
    expect(find.text('Accept'), findsOneWidget);
    expect(find.text('Decline'), findsOneWidget);
  });

  testWidgets(
      'ChatScreen for group shows joined notice, sender name and undelivered count',
      (tester) async {
    const g = GroupInfo(
      groupId: 'g4',
      name: 'Chat Group',
      version: 1,
      ownerId: 'alice',
      closed: false,
      myRole: GroupRole.owner,
      myJoinedVersion: 0,
    );
    final convId = Conversation.groupConversationId('g4');
    const members = [
      GroupMember(
        groupId: 'g4',
        userId: 'alice',
        displayName: 'Alice',
        role: GroupRole.owner,
        joinedVersion: 0,
      ),
      GroupMember(
        groupId: 'g4',
        userId: 'bob',
        displayName: 'Bob',
        role: GroupRole.member,
        joinedVersion: 1,
      ),
    ];
    final items = [
      ChatMessage(
        seq: 3,
        id: 'gm-out',
        conversationId: convId,
        outgoing: true,
        body: 'my reply',
        sentAt: DateTime(2026, 12, 10, 12, 2),
        status: MessageStatus.sent,
        undeliveredCount: 2,
      ),
      ChatMessage(
        seq: 2,
        id: 'gm-in',
        conversationId: convId,
        senderUserId: 'bob',
        outgoing: false,
        body: 'hi all',
        sentAt: DateTime(2026, 12, 10, 12, 1),
        status: MessageStatus.received,
      ),
      ChatMessage(
        seq: 1,
        id: 'sys:joined:g4:0',
        conversationId: convId,
        outgoing: false,
        body: 'joined',
        sentAt: DateTime(2026, 12, 10, 12, 0),
        status: MessageStatus.system,
      ),
    ];

    await tester.pumpWidget(wrap(
      ChatScreen.group('g4'),
      overrides: [
        messengerProvider.overrideWith((ref) async => _FakeMessenger('alice')),
        conversationProvider(convId)
            .overrideWith((ref) => Stream.value(groupSummary(g))),
        groupMembersProvider('g4')
            .overrideWith((ref) => Stream.value(members)),
        messagesProvider(convId)
            .overrideWith(() => _FixedHistory(convId, items)),
        readReceiptsProvider.overrideWith((ref) => Stream.value(true)),
      ],
    ));
    await tester.pumpAndSettle();

    expect(find.text('Chat Group'), findsOneWidget);
    expect(find.text('You joined the group'), findsOneWidget);
    expect(find.text('Bob'), findsOneWidget);
    expect(find.text('hi all'), findsOneWidget);
    expect(find.text('my reply'), findsOneWidget);
    expect(find.text('Not delivered to 2 members'), findsOneWidget);
  });

  testWidgets('GroupInfoScreen marks a member whose devices were refused',
      (tester) async {
    const g = GroupInfo(
      groupId: 'g3',
      name: 'Team',
      version: 1,
      ownerId: 'alice',
      closed: false,
      myRole: GroupRole.owner,
      myJoinedVersion: 0,
    );
    const members = [
      GroupMember(
        groupId: 'g3',
        userId: 'alice',
        displayName: 'Alice',
        role: GroupRole.owner,
        joinedVersion: 0,
      ),
      GroupMember(
        groupId: 'g3',
        userId: 'dave',
        displayName: 'Dave',
        role: GroupRole.member,
        joinedVersion: 1,
        rejectedDevices: 1,
      ),
    ];
    await tester.pumpWidget(wrap(
      const GroupInfoScreen(groupId: 'g3'),
      overrides: [
        messengerProvider.overrideWith((ref) async => _FakeMessenger('alice')),
        conversationProvider(Conversation.groupConversationId('g3'))
            .overrideWith((ref) => Stream.value(groupSummary(g))),
        groupMembersProvider('g3')
            .overrideWith((ref) => Stream.value(members)),
      ],
    ));
    await tester.pumpAndSettle();
    expect(find.text('Dave'), findsOneWidget);
    expect(find.text(const StringsEn().memberDeviceProblem), findsOneWidget);
    expect(find.text('Member'), findsNothing);
  });

  testWidgets('GroupInfoScreen rename dialog closes cleanly without assertion',
      (tester) async {
    const g = GroupInfo(
      groupId: 'g4',
      name: 'Old Name',
      version: 1,
      ownerId: 'alice',
      closed: false,
      myRole: GroupRole.owner,
      myJoinedVersion: 0,
    );
    const members = [
      GroupMember(
        groupId: 'g4',
        userId: 'alice',
        displayName: 'Alice',
        role: GroupRole.owner,
        joinedVersion: 0,
      ),
    ];
    final fake = _FakeMessenger('alice');
    await tester.pumpWidget(wrap(
      const GroupInfoScreen(groupId: 'g4'),
      overrides: [
        messengerProvider.overrideWith((ref) async => fake),
        conversationProvider(Conversation.groupConversationId('g4'))
            .overrideWith((ref) => Stream.value(groupSummary(g))),
        groupMembersProvider('g4')
            .overrideWith((ref) => Stream.value(members)),
      ],
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Rename group'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'New Name');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(fake.renamed, [('g4', 'New Name')]);
  });
}
