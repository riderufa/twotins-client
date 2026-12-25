import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../chat/chat_providers.dart';
import '../chat/chat_repository.dart';
import '../l10n/strings.dart';
import 'error_text.dart';

/// Shows the confirmation dialog explaining what blocking [name] does.
/// Returns `true` if the user confirmed blocking.
Future<bool> confirmBlockUserDialog(BuildContext context, String name) async {
  final s = S.of(context);
  final displayName = name.isEmpty ? s.unknownMember : name;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(s.blockConfirmTitle(displayName)),
      content: Text(s.blockConfirmBody(displayName)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(s.cancel),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(
            s.blockUser,
            style: TextStyle(color: Theme.of(ctx).colorScheme.error),
          ),
        ),
      ],
    ),
  );
  return ok == true;
}

/// Lists all users blocked by this account (both contacts and non-contact
/// shared group members) and lets the user unblock them.
class BlockedUsersScreen extends ConsumerStatefulWidget {
  const BlockedUsersScreen({super.key});

  @override
  ConsumerState<BlockedUsersScreen> createState() => _BlockedUsersScreenState();
}

class _BlockedUsersScreenState extends ConsumerState<BlockedUsersScreen> {
  final _busy = <String>{};

  Future<void> _unblock(BlockedUser user) async {
    if (_busy.contains(user.userId)) return;
    setState(() => _busy.add(user.userId));
    try {
      final m = await ref.read(messengerProvider.future);
      await m?.unblockUser(user.userId);
    } on Object catch (e) {
      if (mounted) {
        final msg = errorText(S.of(context), e);
        if (msg != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(msg)));
        }
      }
    } finally {
      if (mounted) setState(() => _busy.remove(user.userId));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final blocked = ref.watch(blockedUsersProvider);
    return Scaffold(
      appBar: AppBar(title: Text(s.blockedUsersTitle)),
      body: switch (blocked) {
        AsyncData(value: final list) when list.isEmpty => Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Text(s.noBlockedUsers, textAlign: TextAlign.center),
            ),
          ),
        AsyncData(value: final list) => ListView.separated(
            itemCount: list.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final user = list[i];
              final busy = _busy.contains(user.userId);
              final name = user.displayName.isEmpty
                  ? s.unknownMember
                  : user.displayName;
              return ListTile(
                leading: const CircleAvatar(child: Icon(Icons.block)),
                title: Text(name),
                trailing: TextButton(
                  onPressed: busy ? null : () => _unblock(user),
                  child: busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(s.unblockUser),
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
