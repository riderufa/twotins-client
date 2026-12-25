import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../auth/auth_controller.dart';
import '../chat/chat_providers.dart';
import '../chat/chat_repository.dart';
import '../l10n/strings.dart';
import 'add_contact_screen.dart';
import 'chat_screen.dart';
import 'create_group_screen.dart';
import 'error_text.dart';
import 'group_invites_screen.dart';
import 'settings_screen.dart';
import 'widgets.dart';

class ChatsScreen extends ConsumerWidget {
  const ChatsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = S.of(context);
    final chats = ref.watch(chatsProvider);
    final pendingInvites =
        ref.watch(groupInvitesProvider).value?.length ?? 0;
    return Scaffold(
      appBar: AppBar(
        title: Text(s.chatsTitle),
        actions: [
          IconButton(
            tooltip: s.groupInvitesTitle,
            icon: pendingInvites > 0
                ? Badge.count(
                    count: pendingInvites,
                    child: const Icon(Icons.mail_outline),
                  )
                : const Icon(Icons.mail_outline),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => const GroupInvitesScreen(),
            )),
          ),
          IconButton(
            tooltip: s.newGroup,
            icon: const Icon(Icons.group_add_outlined),
            onPressed: () => _createGroup(context),
          ),
          IconButton(
            tooltip: s.settingsTitle,
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => const SettingsScreen(),
            )),
          ),
          IconButton(
            tooltip: s.signOut,
            icon: const Icon(Icons.logout),
            onPressed: () => _confirmSignOut(context, ref),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        tooltip: s.addContact,
        onPressed: () => _addContact(context),
        child: const Icon(Icons.person_add_alt_1),
      ),
      body: switch (chats) {
        AsyncData(value: final list) when list.isEmpty => Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Text(s.chatsEmpty, textAlign: TextAlign.center),
            ),
          ),
        AsyncData(value: final list) => ListView.separated(
            itemCount: list.length,
            separatorBuilder: (_, _) => const Divider(height: 1, indent: 72),
            itemBuilder: (context, i) =>
                _ChatTile(list[i], key: ValueKey(list[i].id)),
          ),
        AsyncError(:final error) => Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Text(errorText(s, error) ?? '', textAlign: TextAlign.center),
            ),
          ),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }

  Future<void> _addContact(BuildContext context) async {
    final contact = await Navigator.of(context).push<Contact>(
      MaterialPageRoute(builder: (_) => const AddContactScreen()),
    );
    if (contact != null && context.mounted) {
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => ChatScreen.direct(contact.userId),
      ));
    }
  }

  Future<void> _createGroup(BuildContext context) async {
    final group = await Navigator.of(context).push<GroupInfo>(
      MaterialPageRoute(builder: (_) => const CreateGroupScreen()),
    );
    if (group != null && context.mounted) {
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => ChatScreen.group(group.groupId),
      ));
    }
  }

  Future<void> _confirmSignOut(BuildContext context, WidgetRef ref) async {
    final s = S.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(s.signOutQuestion),
        content: Text(s.signOutExplainer),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(s.signOut),
          ),
        ],
      ),
    );
    if (ok == true) await ref.read(authProvider.notifier).signOut();
  }
}

class _ChatTile extends StatelessWidget {
  const _ChatTile(this.chat, {super.key});
  final ChatSummary chat;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final c = chat.contact;
    final last = chat.last;
    final unread = chat.conversation.unreadCount;
    final scheme = Theme.of(context).colorScheme;
    final preview = switch (last) {
      null => '',
      ChatMessage(status: MessageStatus.undecryptable) => s.undecryptable,
      ChatMessage(status: MessageStatus.unsupported) => s.unsupportedMessage,
      ChatMessage(status: MessageStatus.system, :final body) =>
        systemNoticeText(s, body),
      ChatMessage(outgoing: true, :final attachment, :final body)
          when attachment != null =>
        '${s.you}: ${_attachmentPreview(s, attachment, body)}',
      ChatMessage(:final attachment, :final body) when attachment != null =>
        _attachmentPreview(s, attachment, body),
      ChatMessage(outgoing: true, :final body) => '${s.you}: $body',
      ChatMessage(:final body) => body,
    };
    final isDeleted = c != null && c.isDeleted;
    final isBlocked = !isDeleted && chat.isBlocked;
    final title = chat.title.isNotEmpty
        ? chat.title
        : (chat.isGroup ? s.groupNameDefault : '');
    final subtitleText = isDeleted
        ? (preview.isEmpty
            ? s.accountDeletedLabel
            : '${s.accountDeletedLabel} · $preview')
        : isBlocked
            ? (preview.isEmpty
                ? s.blockedLabel
                : '${s.blockedLabel} · $preview')
            : preview;
    return ListTile(
      leading: CircleAvatar(
        child: chat.isGroup
            ? const Icon(Icons.group)
            : isDeleted
                ? const Icon(Icons.person_off_outlined)
                : isBlocked
                    ? const Icon(Icons.block)
                    : Text(_initials(title)),
      ),
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(subtitleText, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: c != null && c.needsConfirmation && !isBlocked
          ? Tooltip(
              message: keyBannerText(s, c),
              child: Icon(keyStateIcon(c), color: scheme.error))
          : last == null && unread == 0
              ? null
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    if (last != null)
                      Text(_time(context, last.sentAt),
                          style: Theme.of(context).textTheme.bodySmall),
                    if (unread > 0)
                      Badge.count(
                        count: unread,
                        backgroundColor: scheme.primary,
                        textColor: scheme.onPrimary,
                      ),
                  ],
                ),
      onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => ChatScreen(conversationId: chat.id),
      )),
    );
  }
}

String _attachmentPreview(S s, AttachmentRecord att, String caption) {
  final label = switch (att.kind) {
    AttachmentKind.image => s.attachmentPhotoLabel,
    AttachmentKind.video => s.attachmentVideoLabel,
    AttachmentKind.file => att.displayName,
  };
  return caption.isEmpty ? label : '$label: $caption';
}

String _initials(String name) {
  final parts = name.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty);
  return parts.take(2).map((p) => p.characters.first.toUpperCase()).join();
}

String _time(BuildContext context, DateTime t) {
  final now = DateTime.now();
  final loc = MaterialLocalizations.of(context);
  if (t.year == now.year && t.month == now.month && t.day == now.day) {
    return loc.formatTimeOfDay(TimeOfDay.fromDateTime(t));
  }
  return loc.formatShortMonthDay(t);
}
