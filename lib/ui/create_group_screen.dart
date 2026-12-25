import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../chat/chat_providers.dart';
import '../chat/chat_repository.dart';
import '../l10n/strings.dart';
import 'error_text.dart';

/// Creates a new group with a local name and optionally invites selected
/// contacts right away. Returns the created [GroupInfo] on success.
class CreateGroupScreen extends ConsumerStatefulWidget {
  const CreateGroupScreen({super.key});

  @override
  ConsumerState<CreateGroupScreen> createState() => _CreateGroupScreenState();
}

class _CreateGroupScreenState extends ConsumerState<CreateGroupScreen> {
  final _name = TextEditingController();
  final _selected = <String>{};
  List<Contact>? _contacts;
  bool _creating = false;

  @override
  void initState() {
    super.initState();
    _loadContacts();
  }

  Future<void> _loadContacts() async {
    final m = await ref.read(messengerProvider.future);
    final blockedIds = await m?.repo.blockedUserIds() ?? const <String>{};
    final list = (await m?.repo.contacts() ?? const <Contact>[])
        .where((c) => !c.isDeleted && !blockedIds.contains(c.userId))
        .toList();
    if (mounted) setState(() => _contacts = list);
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final name = _name.text.trim();
    if (name.isEmpty || _creating) return;
    setState(() => _creating = true);
    try {
      final m = await ref.read(messengerProvider.future);
      if (m == null) return;
      final group = await m.createGroup(name);
      for (final uid in _selected) {
        try {
          await m.inviteToGroup(group.groupId, uid);
        } on Object catch (e) {
          if (mounted) {
            final msg = errorText(S.of(context), e);
            if (msg != null) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(SnackBar(content: Text(msg)));
            }
          }
        }
      }
      if (mounted) Navigator.of(context).pop(group);
    } on Object catch (e) {
      if (mounted) {
        final msg = errorText(S.of(context), e);
        if (msg != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(msg)));
        }
      }
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final contacts = _contacts;
    return Scaffold(
      appBar: AppBar(title: Text(s.newGroup)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(16),
            child: TextField(
              controller: _name,
              autofocus: true,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(
                labelText: s.groupNameLabel,
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ),
          if (contacts != null && contacts.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(s.selectContactsToInvite,
                    style: Theme.of(context).textTheme.titleSmall),
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: contacts.length,
                itemBuilder: (context, i) {
                  final c = contacts[i];
                  return CheckboxListTile(
                    value: _selected.contains(c.userId),
                    title: Text(c.displayName),
                    onChanged: _creating
                        ? null
                        : (v) => setState(() {
                              if (v == true) {
                                _selected.add(c.userId);
                              } else {
                                _selected.remove(c.userId);
                              }
                            }),
                  );
                },
              ),
            ),
          ] else
            const Spacer(),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed:
                      _creating || _name.text.trim().isEmpty ? null : _create,
                  child: _creating
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(s.createGroupAction),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
