import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../chat/chat_providers.dart';
import '../chat/chat_repository.dart';
import '../l10n/strings.dart';
import 'chat_screen.dart';
import 'error_text.dart';

/// Lists incoming pending group invites; lets the user accept or decline each.
class GroupInvitesScreen extends ConsumerStatefulWidget {
  const GroupInvitesScreen({super.key});

  @override
  ConsumerState<GroupInvitesScreen> createState() => _GroupInvitesScreenState();
}

class _GroupInvitesScreenState extends ConsumerState<GroupInvitesScreen> {
  final _busy = <String>{};

  Future<void> _respond(GroupInviteInfo inv, {required bool accept}) async {
    if (_busy.contains(inv.inviteId)) return;
    setState(() => _busy.add(inv.inviteId));
    try {
      final m = await ref.read(messengerProvider.future);
      if (m == null) return;
      final group = await m.respondGroupInvite(inv.inviteId, accept: accept);
      if (accept && group != null && mounted) {
        await Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
          builder: (_) => ChatScreen.group(group.groupId),
        ));
      }
    } on Object catch (e) {
      if (mounted) {
        final msg = errorText(S.of(context), e);
        if (msg != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(msg)));
        }
      }
    } finally {
      if (mounted) setState(() => _busy.remove(inv.inviteId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final invites = ref.watch(groupInvitesProvider);
    return Scaffold(
      appBar: AppBar(title: Text(s.groupInvitesTitle)),
      body: switch (invites) {
        AsyncData(value: final list) when list.isEmpty => Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Text(s.noGroupInvites, textAlign: TextAlign.center),
            ),
          ),
        AsyncData(value: final list) => ListView.separated(
            itemCount: list.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final inv = list[i];
              final busy = _busy.contains(inv.inviteId);
              final title = (inv.groupName?.isNotEmpty ?? false)
                  ? inv.groupName!
                  : s.groupNameDefault;
              return ListTile(
                leading: const CircleAvatar(child: Icon(Icons.group)),
                title: Text(title),
                subtitle: Text(s.invitedBy(inv.inviterName)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextButton(
                      onPressed:
                          busy ? null : () => _respond(inv, accept: false),
                      child: Text(s.decline),
                    ),
                    FilledButton(
                      onPressed:
                          busy ? null : () => _respond(inv, accept: true),
                      child: Text(s.accept),
                    ),
                  ],
                ),
              );
            },
          ),
        AsyncError(:final error) => Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child:
                  Text(errorText(s, error) ?? '', textAlign: TextAlign.center),
            ),
          ),
        _ => const Center(child: CircularProgressIndicator()),
      },
    );
  }
}
