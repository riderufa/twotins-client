import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../chat/chat_providers.dart';
import '../chat/chat_repository.dart';
import '../l10n/strings.dart';
import 'blocked_users_screen.dart';
import 'error_text.dart';
import 'report_screen.dart';

/// Group details, member list and role-appropriate actions:
/// - owner: invite contacts, remove member, transfer ownership, close group
///   (only when alone), rename group (when supported);
/// - member: leave group.
/// Actions unavailable to the current role are not shown.
class GroupInfoScreen extends ConsumerStatefulWidget {
  const GroupInfoScreen({super.key, required this.groupId});

  final String groupId;

  @override
  ConsumerState<GroupInfoScreen> createState() => _GroupInfoScreenState();
}

class _GroupInfoScreenState extends ConsumerState<GroupInfoScreen> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } on Object catch (e) {
      if (mounted) {
        final msg = errorText(S.of(context), e);
        if (msg != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(msg)));
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirm(String title, String content, String action) async {
    final s = S.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _inviteContacts(List<GroupMember> members) async {
    final s = S.of(context);
    final m = await ref.read(messengerProvider.future);
    if (m == null || !mounted) return;
    final memberIds = {for (final x in members) x.userId};
    final blockedIds = await m.repo.blockedUserIds();
    final all = await m.repo.contacts();
    final candidates = all
        .where((c) =>
            !c.isDeleted &&
            !blockedIds.contains(c.userId) &&
            !memberIds.contains(c.userId))
        .toList();
    if (!mounted) return;
    if (candidates.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(s.noContactsToInvite)));
      return;
    }
    final picked = await showDialog<Contact>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(s.inviteMembers),
        children: [
          for (final c in candidates)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, c),
              child: Text(c.displayName),
            ),
        ],
      ),
    );
    if (picked == null) return;
    await _run(() => m.inviteToGroup(widget.groupId, picked.userId));
  }

  Future<void> _removeMember(GroupMember member) async {
    final s = S.of(context);
    if (!await _confirm(
      s.removeMember,
      s.confirmRemoveMember(member.displayName),
      s.removeMember,
    )) {
      return;
    }
    final m = await ref.read(messengerProvider.future);
    if (m == null) return;
    await _run(() => m.removeGroupMember(widget.groupId, member.userId));
  }

  Future<void> _transferOwnership(GroupMember member) async {
    final s = S.of(context);
    if (!await _confirm(
      s.transferOwnership,
      s.confirmTransferOwnership(member.displayName),
      s.transferOwnership,
    )) {
      return;
    }
    final m = await ref.read(messengerProvider.future);
    if (m == null) return;
    await _run(() => m.transferGroupOwner(widget.groupId, member.userId));
  }

  Future<void> _leaveGroup() async {
    final s = S.of(context);
    if (!await _confirm(s.leaveGroup, s.confirmLeaveGroup, s.leaveGroup)) {
      return;
    }
    final m = await ref.read(messengerProvider.future);
    if (m == null) return;
    await _run(() => m.leaveGroup(widget.groupId));
  }

  Future<void> _renameGroup(String currentName) async {
    final next = await showDialog<String>(
      context: context,
      builder: (_) => _RenameGroupDialog(initialName: currentName),
    );
    if (next == null || next.isEmpty || next == currentName) return;
    final m = await ref.read(messengerProvider.future);
    if (m == null) return;
    await _run(() => m.renameGroup(widget.groupId, next));
  }

  Future<void> _closeGroup() async {
    final s = S.of(context);
    if (!await _confirm(s.closeGroup, s.confirmCloseGroup, s.closeGroup)) {
      return;
    }
    final m = await ref.read(messengerProvider.future);
    if (m == null) return;
    await _run(() => m.closeGroup(widget.groupId));
  }

  Future<void> _blockMember(GroupMember member) async {
    final name = member.displayName.isEmpty
        ? S.of(context).unknownMember
        : member.displayName;
    if (!await confirmBlockUserDialog(context, name)) return;
    if (!mounted) return;
    final m = await ref.read(messengerProvider.future);
    if (m == null) return;
    await _run(() => m.blockUser(member.userId));
  }

  Future<void> _unblockMember(GroupMember member) async {
    final m = await ref.read(messengerProvider.future);
    if (m == null) return;
    await _run(() => m.unblockUser(member.userId));
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final convId = Conversation.groupConversationId(widget.groupId);
    final chat = ref.watch(conversationProvider(convId)).value;
    final group = chat?.group;
    final membersAsync = ref.watch(groupMembersProvider(widget.groupId));
    final members = membersAsync.value ?? const <GroupMember>[];
    final myUserId = ref.watch(messengerProvider).value?.userId;
    final blockedIds = ref.watch(blockedUserIdsProvider);

    final isOwner = group?.isOwner ?? false;
    final isActive = group?.isActiveMember ?? false;
    final isAlone = members.length <= 1;
    final title = (group?.name.isNotEmpty ?? false)
        ? group!.name
        : s.groupNameDefault;

    return Scaffold(
      appBar: AppBar(title: Text(s.groupInfoTitle)),
      body: group == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              children: [
                ListTile(
                  leading: const CircleAvatar(child: Icon(Icons.group)),
                  title: Text(title,
                      style: Theme.of(context).textTheme.titleLarge),
                  subtitle: group.closed
                      ? Text(s.groupClosedNotice)
                      : !isActive
                          ? Text(s.groupNotMemberNotice)
                          : null,
                ),
                const Divider(),
                if (isOwner) ...[
                  ListTile(
                    leading: const Icon(Icons.edit_outlined),
                    title: Text(s.renameGroup),
                    enabled: !_busy,
                    onTap: () => _renameGroup(group.name),
                  ),
                  ListTile(
                    leading: const Icon(Icons.person_add_alt_1),
                    title: Text(s.inviteMembers),
                    enabled: !_busy,
                    onTap: () => _inviteContacts(members),
                  ),
                ],
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Text(
                    '${s.groupMembersTitle} (${members.length})',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                for (final member in members) ...[
                  Builder(builder: (context) {
                    final memberBlocked = blockedIds.contains(member.userId);
                    final roleLabel = member.role == GroupRole.owner
                        ? s.roleOwner
                        : s.roleMember;
                    return ListTile(
                      leading: CircleAvatar(
                        child: Icon(memberBlocked ? Icons.block : Icons.person),
                      ),
                      title: Text(member.displayName.isEmpty
                          ? s.unknownMember
                          : member.displayName),
                      subtitle: member.hasDeviceProblem
                          ? Text(s.memberDeviceProblem,
                              style: TextStyle(
                                  color: Theme.of(context).colorScheme.error))
                          : Text(memberBlocked
                              ? '$roleLabel · ${s.blockedLabel}'
                              : roleLabel),
                      trailing: member.userId != myUserId
                          ? PopupMenuButton<String>(
                              enabled: !_busy,
                              onSelected: (action) {
                                switch (action) {
                                  case 'transfer':
                                    _transferOwnership(member);
                                  case 'remove':
                                    _removeMember(member);
                                  case 'block':
                                    _blockMember(member);
                                  case 'unblock':
                                    _unblockMember(member);
                                  case 'report':
                                    Navigator.of(context).push(
                                      MaterialPageRoute<void>(
                                        builder: (_) => ReportScreen(
                                          targetUserId: member.userId,
                                          targetUserName: member.displayName,
                                          targetGroupId: widget.groupId,
                                          targetGroupName: title,
                                          conversationId: convId,
                                        ),
                                      ),
                                    );
                                }
                              },
                              itemBuilder: (_) => [
                                if (isOwner) ...[
                                  PopupMenuItem(
                                    value: 'transfer',
                                    child: Text(s.transferOwnership),
                                  ),
                                  PopupMenuItem(
                                    value: 'remove',
                                    child: Text(s.removeMember),
                                  ),
                                ],
                                PopupMenuItem(
                                  value: memberBlocked ? 'unblock' : 'block',
                                  child: Text(memberBlocked
                                      ? s.unblockUser
                                      : s.blockUser),
                                ),
                                PopupMenuItem(
                                  value: 'report',
                                  child: Text(s.report),
                                ),
                              ],
                            )
                          : null,
                    );
                  }),
                ],
                const Divider(),
                ListTile(
                  leading: Icon(Icons.flag_outlined,
                      color: Theme.of(context).colorScheme.error),
                  title: Text(s.reportGroupTitle,
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.error)),
                  enabled: !_busy,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ReportScreen(
                        targetGroupId: widget.groupId,
                        targetGroupName: title,
                        conversationId: convId,
                      ),
                    ),
                  ),
                ),
                if (isActive && !isOwner)
                  ListTile(
                    leading: Icon(Icons.exit_to_app,
                        color: Theme.of(context).colorScheme.error),
                    title: Text(s.leaveGroup,
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error)),
                    enabled: !_busy,
                    onTap: _leaveGroup,
                  ),
                if (isOwner && isAlone)
                  ListTile(
                    leading: Icon(Icons.delete_forever_outlined,
                        color: Theme.of(context).colorScheme.error),
                    title: Text(s.closeGroup,
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error)),
                    enabled: !_busy,
                    onTap: _closeGroup,
                  ),
              ],
            ),
    );
  }
}

/// Owns its [TextEditingController] for the full lifetime of the dialog route
/// (including its exit animation) so the controller is disposed only after the
/// `TextField` unmounts.
class _RenameGroupDialog extends StatefulWidget {
  const _RenameGroupDialog({required this.initialName});
  final String initialName;

  @override
  State<_RenameGroupDialog> createState() => _RenameGroupDialogState();
}

class _RenameGroupDialogState extends State<_RenameGroupDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return AlertDialog(
      title: Text(s.renameGroup),
      content: TextField(
        controller: _controller,
        autofocus: true,
        textCapitalization: TextCapitalization.sentences,
        decoration: InputDecoration(labelText: s.groupNameLabel),
        onSubmitted: (v) => Navigator.pop(context, v.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(s.cancel),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _controller.text.trim()),
          child: Text(s.save),
        ),
      ],
    );
  }
}
