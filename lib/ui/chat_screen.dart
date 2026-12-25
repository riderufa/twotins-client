import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../chat/attachments/open_policy.dart';
import '../chat/chat_providers.dart';
import '../chat/chat_repository.dart';
import '../chat/lifecycle.dart';
import '../l10n/strings.dart';
import 'attachment_viewer_screen.dart';
import 'contact_screen.dart';
import 'error_text.dart';
import 'group_info_screen.dart';
import 'report_screen.dart';
import 'widgets.dart';

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key, required this.conversationId});

  /// The direct chat with [peerUserId].
  ChatScreen.direct(String peerUserId, {Key? key})
      : this(key: key, conversationId: Conversation.directId(peerUserId));

  /// The group chat for [groupId].
  ChatScreen.group(String groupId, {Key? key})
      : this(
            key: key,
            conversationId: Conversation.groupConversationId(groupId));

  final String conversationId;

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  final _input = TextEditingController();
  bool _sending = false;
  bool _unblocking = false;

  /// The contact of this direct chat, once the conversation is loaded.
  String? _peer;

  /// The group id of this group chat, once the conversation is loaded.
  String? _groupId;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  /// Near the top of the history (the list is reversed): load older messages.
  bool _onScroll(ScrollNotification n) {
    if (n.metrics.extentAfter < 600) {
      unawaited(ref
          .read(messagesProvider(widget.conversationId).notifier)
          .loadMore()
          .catchError((Object _) {}));
    }
    return false;
  }

  /// Marks the chat read after this frame if [shouldMarkRead] allows it now
  /// and still does then. Called on every build: the screen rebuilds when
  /// messages change, when the app comes back on screen
  /// ([appLifecycleProvider]) and when a route above it is popped
  /// ([ModalRoute.of] dependency), so unread messages that arrived while the
  /// user could not see them are marked as soon as they can.
  void _maybeMarkRead(bool hasUnread, ModalRoute<Object?>? route) {
    bool allowed() => shouldMarkRead(
          lifecycle: ref.read(appLifecycleProvider),
          routeIsCurrent: route?.isCurrent ?? true,
          hasUnread: hasUnread,
        );
    if (!allowed()) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && allowed()) _markRead();
    });
  }

  Future<void> _markRead() async {
    try {
      // Calls during a run are not lost: markRead repeats once for them.
      final m = await ref.read(messengerProvider.future);
      final peer = _peer;
      final groupId = _groupId;
      if (peer != null) {
        await m?.markRead(peer);
      } else if (groupId != null) {
        await m?.markGroupRead(groupId);
      }
    } on Object {
      // Offline or transient error: retried on the next rebuild with unread
      // messages (new message, back on screen, chat opened again).
    }
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    final peer = _peer;
    final groupId = _groupId;
    if (text.isEmpty || _sending || (peer == null && groupId == null)) return;
    setState(() => _sending = true);
    try {
      final m = await ref.read(messengerProvider.future);
      if (groupId != null) {
        await m?.sendGroupText(groupId, text);
      } else if (peer != null) {
        await m?.sendText(peer, text);
      }
      _input.clear();
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  /// Confirms what the user saw ([seen]); if the key or device changed in
  /// the meantime nothing is confirmed and the user is told to check again.
  Future<void> _confirmKey(Contact seen) async {
    try {
      final peer = _peer;
      if (peer == null) return;
      final m = await ref.read(messengerProvider.future);
      final done = await m?.confirmKeyChange(peer, seen: seen) ?? true;
      if (!done && mounted) _snack(S.of(context).keyChangedAgain);
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    }
  }

  /// A device recorded for someone else is moved to this contact only after
  /// the user confirms it in a dialog.
  Future<void> _trustDevice(Contact seen) async {
    final name = seen.displayName;
    final s = S.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(s.trustDeviceTitle),
        content: Text(seen.conflictOtherUser
            ? s.trustDeviceBody(name)
            : s.trustNewDeviceBody(name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s.trustDevice),
          ),
        ],
      ),
    );
    if (ok == true) await _confirmKey(seen);
  }

  /// "Don't trust": rejects what the user saw ([seen]) after a dialog.
  Future<void> _reject(Contact seen) async {
    final s = S.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(s.dontTrustTitle),
        content: Text(s.dontTrustBody(seen.displayName)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s.dontTrust),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      final m = await ref.read(messengerProvider.future);
      final done = await m?.rejectKeyChange(seen.userId, seen: seen) ?? true;
      if (!done && mounted) _snack(S.of(context).keyChangedAgain);
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    }
  }

  void _openSafetyNumber(String peer) => Navigator.of(context).push(
        MaterialPageRoute<void>(
            builder: (_) => SafetyNumberScreen(peerUserId: peer)),
      );

  Future<void> _sendAgain() async {
    try {
      final peer = _peer;
      if (peer == null) return;
      final m = await ref.read(messengerProvider.future);
      await m?.sendAgain(peer);
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    }
  }

  Future<void> _pickAndSendAttachment() async {
    final s = S.of(context);
    final choice = await showModalBottomSheet<AttachmentKind>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_outlined),
              title: Text(s.attachPhoto),
              onTap: () => Navigator.of(context).pop(AttachmentKind.image),
            ),
            ListTile(
              leading: const Icon(Icons.videocam_outlined),
              title: Text(s.attachVideo),
              onTap: () => Navigator.of(context).pop(AttachmentKind.video),
            ),
            ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: Text(s.attachDocument),
              onTap: () => Navigator.of(context).pop(AttachmentKind.file),
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;

    final String sourcePath;
    final String name;
    final String mime;

    try {
      switch (choice) {
        case AttachmentKind.image:
          // `imageQuality: 95` transcodes iOS HEIC/HEIF photos to JPEG so
          // Rust strips EXIF/GPS while preserving Orientation.
          final picked = await ImagePicker().pickImage(
            source: ImageSource.gallery,
            imageQuality: 95,
            requestFullMetadata: false,
          );
          if (picked == null) return; // Cancelled: draft text stays untouched.
          sourcePath = picked.path;
          name = picked.name.isNotEmpty ? picked.name : p.basename(picked.path);
          mime = picked.mimeType ?? _guessMime(name, choice);
        case AttachmentKind.video:
          final picked =
              await ImagePicker().pickVideo(source: ImageSource.gallery);
          if (picked == null) return;
          sourcePath = picked.path;
          name = picked.name.isNotEmpty ? picked.name : p.basename(picked.path);
          mime = picked.mimeType ?? _guessMime(name, choice);
        case AttachmentKind.file:
          final files = await FilePicker.pickFiles();
          final f = files.firstOrNull;
          final pickedPath = f?.path;
          if (f == null || pickedPath == null) return;
          sourcePath = pickedPath;
          name = f.name.isNotEmpty ? f.name : p.basename(sourcePath);
          mime = _guessMime(name, choice);
      }
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
      return;
    }

    if (!mounted) return;
    // Warn before sending HEIC/HEIF/AVIF/TIFF images whose metadata cannot be
    // stripped locally.
    if (await AttachmentOpenPolicy.isUnstrippedImageFormat(name,
        filePath: sourcePath)) {
      if (!mounted) return;
      final proceed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(s.unstrippedMetadataTitle),
          content: Text(s.unstrippedMetadataBody(name)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(s.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(s.sendAnyway),
            ),
          ],
        ),
      );
      if (proceed != true) {
        final m = ref.read(messengerProvider).value;
        unawaited(m?.attachments?.storage
            .deleteTempPickerCopyIfInCache(sourcePath)
            .catchError((Object _) {}));
        if (choice == AttachmentKind.file) {
          unawaited(
              FilePicker.clearTemporaryFiles().catchError((Object _) => null));
        }
        return;
      }
    }

    if (!mounted) return;
    final peer = _peer;
    final groupId = _groupId;
    if (peer == null && groupId == null) return;
    final caption = _input.text.trim();
    _input.clear();

    try {
      final m = await ref.read(messengerProvider.future);
      if (groupId != null) {
        await m?.sendGroupAttachment(
          groupId,
          sourcePath: sourcePath,
          originalName: name,
          mime: mime,
          kind: choice,
          caption: caption.isEmpty ? null : caption,
        );
      } else if (peer != null) {
        await m?.sendAttachment(
          peer,
          sourcePath: sourcePath,
          originalName: name,
          mime: mime,
          kind: choice,
          caption: caption.isEmpty ? null : caption,
        );
      }
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    } finally {
      if (choice == AttachmentKind.file) {
        unawaited(FilePicker.clearTemporaryFiles().catchError((Object _) => null));
      }
    }
  }

  Future<void> _downloadAttachment(AttachmentRecord att) async {
    try {
      final m = await ref.read(messengerProvider.future);
      await m?.downloadAttachment(att.messageId);
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    }
  }

  Future<void> _retryAttachmentUpload(AttachmentRecord att) async {
    try {
      final m = await ref.read(messengerProvider.future);
      await m?.retryAttachmentUpload(att.messageId);
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    }
  }

  Future<void> _cancelAttachmentUpload(AttachmentRecord att) async {
    try {
      final m = await ref.read(messengerProvider.future);
      await m?.cancelAttachmentUpload(att.messageId);
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    }
  }

  Future<void> _deleteMessage(String messageId) async {
    try {
      final m = await ref.read(messengerProvider.future);
      await m?.deleteMessage(messageId);
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    }
  }

  Future<void> _openAttachment(AttachmentRecord att) async {
    if (!att.isReadyLocally) return;
    if (att.kind == AttachmentKind.image || att.kind == AttachmentKind.video) {
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => AttachmentViewerScreen(attachment: att),
      ));
      return;
    }
    if (AttachmentOpenPolicy.canOpenExternally(att.displayName)) {
      await _openInExternal(att);
    } else {
      await _exportAttachment(att);
    }
  }

  Future<void> _openInExternal(AttachmentRecord att) async {
    final safeMime = AttachmentOpenPolicy.safeOpenMime(att.displayName);
    if (safeMime == null) {
      await _exportAttachment(att);
      return;
    }
    try {
      final m = await ref.read(messengerProvider.future);
      if (m == null) return;
      final file = await m.decryptAttachmentToPreview(
        att.messageId,
        useSanitizedName: true,
      );
      // Do not delete immediately: external apps read the file asynchronously.
      // Cleaned up on next startup (or 24 h TTL).
      final result = await OpenFilex.open(file.path, type: safeMime);
      if (result.type != ResultType.done && mounted) {
        _snack(S.of(context).attachmentOpenFailed);
      }
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    }
  }

  Future<void> _exportAttachment(AttachmentRecord att) async {
    try {
      final m = await ref.read(messengerProvider.future);
      if (m == null) return;
      final file = await m.decryptAttachmentToPreview(
        att.messageId,
        useSanitizedName: true,
      );
      // Do not delete immediately after share(): Android share targets often
      // read the file asynchronously after share() returns. Cleaned up on next
      // cold start (or 24 h TTL).
      await SharePlus.instance.share(
        ShareParams(files: [XFile(file.path, name: att.displayName)]),
      );
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    }
  }

  void _snack(String? text) {
    if (text == null) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _unblockPeer() async {
    final peer = _peer;
    if (peer == null || _unblocking) return;
    setState(() => _unblocking = true);
    try {
      final m = await ref.read(messengerProvider.future);
      await m?.unblockUser(peer);
    } on Object catch (e) {
      if (mounted) _snack(errorText(S.of(context), e));
    } finally {
      if (mounted) setState(() => _unblocking = false);
    }
  }

  Future<void> _onMessageLongPress(
    ChatMessage message, {
    required bool isGroup,
    required String chatTitle,
    required Contact? contact,
    required Map<String, String> memberNames,
  }) async {
    final s = S.of(context);
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(Icons.flag_outlined,
                  color: Theme.of(ctx).colorScheme.error),
              title: Text(
                s.report,
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
              onTap: () => Navigator.of(ctx).pop('report'),
            ),
          ],
        ),
      ),
    );
    if (action != 'report' || !mounted) return;
    final targetUserId = isGroup ? message.senderUserId : _peer;
    if (targetUserId == null) return;
    final targetUserName = isGroup
        ? (memberNames[targetUserId] ?? s.unknownMember)
        : (contact?.displayName ?? '');
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ReportScreen(
          targetUserId: targetUserId,
          targetUserName: targetUserName,
          targetGroupId: isGroup ? _groupId : null,
          targetGroupName: isGroup ? chatTitle : null,
          conversationId: widget.conversationId,
          initialMessage: message,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final chat = ref.watch(conversationProvider(widget.conversationId)).value;
    final contact = chat?.contact;
    final group = chat?.group;
    final isGroup = chat?.isGroup ?? false;
    _peer = chat?.conversation.peerUserId;
    _groupId = chat?.conversation.groupId;
    final members = _groupId == null
        ? const <GroupMember>[]
        : (ref.watch(groupMembersProvider(_groupId!)).value ??
            const <GroupMember>[]);
    final memberNames = {
      for (final m in members)
        if (m.displayName.isNotEmpty) m.userId: m.displayName,
    };
    final messages = ref.watch(messagesProvider(widget.conversationId));
    final readReceipts = ref.watch(readReceiptsProvider).value ?? true;
    // Rebuild when the app leaves or comes back to the screen.
    ref.watch(appLifecycleProvider);
    // The conversation counts unread messages, also ones older than the
    // loaded page; it changes when a message arrives or is marked read.
    final hasUnread = (chat?.conversation.unreadCount ?? 0) > 0;
    _maybeMarkRead(hasUnread, ModalRoute.of(context));

    final isPeerDeleted = !isGroup && (contact?.isDeleted ?? false);
    final blockedIds = ref.watch(blockedUserIdsProvider);
    final isPeerBlocked = !isGroup &&
        !isPeerDeleted &&
        ((chat?.isBlocked ?? false) ||
            (_peer != null && blockedIds.contains(_peer)));
    final title = (chat?.title.isNotEmpty ?? false)
        ? chat!.title
        : (isGroup ? s.groupNameDefault : '');
    final canSend = isGroup
        ? (group?.isActiveMember ?? false)
        : (_peer != null && !isPeerDeleted && !isPeerBlocked);

    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        actions: [
          if (_peer != null)
            IconButton(
              tooltip: s.contactInfo,
              icon: const Icon(Icons.person_outline),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ContactScreen(peerUserId: _peer!),
                ),
              ),
            ),
          if (_groupId != null)
            IconButton(
              tooltip: s.groupInfoTitle,
              icon: const Icon(Icons.info_outline),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => GroupInfoScreen(groupId: _groupId!),
                ),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          if (contact != null && contact.needsConfirmation && !isPeerBlocked)
            MaterialBanner(
              leading: Icon(keyStateIcon(contact)),
              content: Text(keyBannerText(s, contact)),
              actions: [
                TextButton(
                    onPressed: () => _openSafetyNumber(contact.userId),
                    child: Text(s.checkSafetyNumber)),
                if (contact.deviceConflict || contact.keyChanged)
                  TextButton(
                      onPressed: () => _reject(contact),
                      child: Text(s.dontTrust)),
                if (contact.deviceConflict)
                  TextButton(
                      onPressed: () => _trustDevice(contact),
                      child: Text(s.trustDevice))
                else if (contact.keyChanged)
                  TextButton(
                      onPressed: () => _confirmKey(contact),
                      child: Text(s.confirmNewKey)),
              ],
            ),
          if ((chat?.deferredCount ?? 0) > 0 && !isPeerBlocked)
            Padding(
              key: const ValueKey('deferred-notice'),
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: _NoticeBox(s.deferredNotice(chat!.deferredCount)),
            ),
          Expanded(
            child: switch (messages) {
              AsyncData(value: final list) when list.isEmpty =>
                Center(child: Text(s.noMessagesYet)),
              AsyncData(value: final list) =>
                NotificationListener<ScrollNotification>(
                  onNotification: _onScroll,
                  child: ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: list.length,
                    itemBuilder: (context, i) {
                      final m = list[i];
                      if (m.status == MessageStatus.system) {
                        return _SystemNotice(m, key: ValueKey(m.id));
                      }
                      final senderLabel = isGroup && !m.outgoing
                          ? (memberNames[m.senderUserId] ?? s.unknownMember)
                          : null;
                      // "Send again" on a held message; one waiting for a
                      // confirmation the banner asks for has none.
                      final canResend = !isGroup &&
                          !isPeerDeleted &&
                          !isPeerBlocked &&
                          m.outgoing &&
                          (m.status == MessageStatus.unreachable ||
                              m.status == MessageStatus.noPqKeys ||
                              (m.status == MessageStatus.blocked &&
                                  !(contact?.needsConfirmation ?? true)));
                      final canReportMessage = !m.outgoing &&
                          !isPeerDeleted &&
                          (isGroup ? m.senderUserId != null : _peer != null);
                      return _Bubble(
                        m,
                        key: ValueKey(m.id),
                        showRead: !isGroup && readReceipts,
                        senderName: senderLabel,
                        onLongPress: canReportMessage
                            ? () => _onMessageLongPress(
                                  m,
                                  isGroup: isGroup,
                                  chatTitle: title,
                                  contact: contact,
                                  memberNames: memberNames,
                                )
                            : null,
                        onResend: canResend ? _sendAgain : null,
                        onDownloadAttachment: m.attachment == null
                            ? null
                            : () => _downloadAttachment(m.attachment!),
                        onOpenAttachment: m.attachment == null
                            ? null
                            : () => _openAttachment(m.attachment!),
                        onExportAttachment: m.attachment == null
                            ? null
                            : () => _exportAttachment(m.attachment!),
                        onCancelUpload: m.attachment == null
                            ? null
                            : () => _cancelAttachmentUpload(m.attachment!),
                        onRetryUpload: m.attachment == null ||
                                isPeerDeleted ||
                                isPeerBlocked
                            ? null
                            : () => _retryAttachmentUpload(m.attachment!),
                        onDeleteMessage: () => _deleteMessage(m.id),
                      );
                    },
                  ),
                ),
              AsyncError(:final error) =>
                Center(child: Text(errorText(s, error) ?? '')),
              _ => const Center(child: CircularProgressIndicator()),
            },
          ),
          if (isGroup && !(group?.isActiveMember ?? true))
            SafeArea(
              top: false,
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Text(
                  (group?.closed ?? false)
                      ? s.groupClosedNotice
                      : s.groupNotMemberNotice,
                  textAlign: TextAlign.center,
                ),
              ),
            )
          else if (isPeerDeleted)
            SafeArea(
              top: false,
              child: Container(
                key: const ValueKey('account-deleted-notice'),
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Text(
                  s.accountDeletedLabel,
                  textAlign: TextAlign.center,
                ),
              ),
            )
          else if (isPeerBlocked)
            SafeArea(
              top: false,
              child: Container(
                key: const ValueKey('blocked-user-banner'),
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Row(
                  children: [
                    Expanded(child: Text(s.youBlockedThisPerson)),
                    const SizedBox(width: 8),
                    FilledButton.tonal(
                      onPressed: _unblocking ? null : _unblockPeer,
                      child: _unblocking
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(s.unblockUser),
                    ),
                  ],
                ),
              ),
            )
          else
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: s.attachFile,
                      onPressed: !canSend ? null : _pickAndSendAttachment,
                      icon: const Icon(Icons.attach_file),
                    ),
                    Expanded(
                      child: TextField(
                        controller: _input,
                        minLines: 1,
                        maxLines: 5,
                        textCapitalization: TextCapitalization.sentences,
                        decoration: InputDecoration(
                          hintText: s.messageHint,
                          border: const OutlineInputBorder(
                            borderRadius: BorderRadius.all(Radius.circular(24)),
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 16, vertical: 10),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton.filled(
                      tooltip: s.send,
                      onPressed: _sending || !canSend ? null : _send,
                      icon: const Icon(Icons.send),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// The banner text for a contact that waits for the user
/// ([Contact.needsConfirmation]).
String keyBannerText(S s, Contact c) {
  final name = c.displayName;
  if (c.deviceConflict) {
    return switch (c.conflictKind) {
      Contact.conflictUnverified => s.deviceUnverifiedBanner(name),
      Contact.conflictSameKey => s.deviceSameKeyBanner(name),
      _ => s.deviceConflictBanner(name),
    };
  }
  if (c.keyChanged) {
    return c.isVerified
        ? s.verifiedKeyChangedBanner(name)
        : s.keyChangedBanner(name);
  }
  return s.keyRejectedBanner(name);
}

/// The icon for a contact's key state (chat banner and chat list).
IconData keyStateIcon(Contact c) {
  if (c.deviceConflict) {
    return c.conflictOtherUser ? Icons.gpp_bad_outlined : Icons.gpp_maybe_outlined;
  }
  if (c.keyChanged) {
    return c.isVerified ? Icons.gpp_bad_outlined : Icons.gpp_maybe_outlined;
  }
  return Icons.block;
}

class _NoticeBox extends StatelessWidget {
  const _NoticeBox(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(text,
              style: Theme.of(context).textTheme.bodySmall,
              textAlign: TextAlign.center),
        ),
      );
}

class _SystemNotice extends StatelessWidget {
  const _SystemNotice(this.m, {super.key});
  final ChatMessage m;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final label = systemNoticeText(s, m.body);
    return Center(
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 6, horizontal: 16),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.bodySmall,
          textAlign: TextAlign.center,
        ),
      ),
    );
  }
}

class _Bubble extends StatelessWidget {
  const _Bubble(
    this.m, {
    super.key,
    required this.showRead,
    this.senderName,
    this.onLongPress,
    this.onResend,
    this.onDownloadAttachment,
    this.onOpenAttachment,
    this.onExportAttachment,
    this.onCancelUpload,
    this.onRetryUpload,
    this.onDeleteMessage,
  });
  final ChatMessage m;
  final bool showRead;
  final String? senderName;
  final VoidCallback? onLongPress;

  /// "Send again" for a held message; null when it has no such action.
  final VoidCallback? onResend;
  final VoidCallback? onDownloadAttachment;
  final VoidCallback? onOpenAttachment;
  final VoidCallback? onExportAttachment;
  final VoidCallback? onCancelUpload;
  final VoidCallback? onRetryUpload;
  final VoidCallback? onDeleteMessage;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final mine = m.outgoing;
    final bg = mine ? scheme.primaryContainer : scheme.surfaceContainerHighest;
    final fg = mine ? scheme.onPrimaryContainer : scheme.onSurface;
    final (IconData? icon, String? tip) = switch (m.status) {
      MessageStatus.uploading => (Icons.cloud_upload_outlined, s.statusUploading),
      MessageStatus.pending => (Icons.schedule, s.statusPending),
      MessageStatus.sent => (Icons.check, s.statusSent),
      MessageStatus.read =>
        showRead ? (Icons.done_all, s.statusRead) : (Icons.check, s.statusSent),
      MessageStatus.failed => (Icons.error_outline, s.statusFailed),
      MessageStatus.blocked => (Icons.pause_circle_outline, s.statusBlocked),
      MessageStatus.noPqKeys => (Icons.error_outline, s.statusNoPqKeys),
      MessageStatus.unreachable => (Icons.error_outline, s.statusUnreachable),
      _ => (null, null),
    };
    final att = m.attachment;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.78),
        child: GestureDetector(
          onLongPress: onLongPress,
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (senderName != null)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                      senderName!,
                      style: text.labelMedium?.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              if (att != null)
                _AttachmentCard(
                  att: att,
                  fg: fg,
                  onDownload: onDownloadAttachment,
                  onOpen: onOpenAttachment,
                  onExport: onExportAttachment,
                  onCancelUpload: onCancelUpload,
                  onRetryUpload: onRetryUpload,
                  onDelete: onDeleteMessage,
                ),
              if (att == null || m.body.isNotEmpty)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: m.status == MessageStatus.undecryptable
                      ? Text(s.undecryptable,
                          style: text.bodyMedium?.copyWith(
                              color: fg, fontStyle: FontStyle.italic))
                      : m.status == MessageStatus.unsupported
                          ? Text(s.unsupportedMessage,
                              style: text.bodyMedium?.copyWith(
                                  color: fg, fontStyle: FontStyle.italic))
                          : Text(m.body,
                              style: text.bodyLarge?.copyWith(color: fg)),
                ),
              const SizedBox(height: 2),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    MaterialLocalizations.of(context)
                        .formatTimeOfDay(TimeOfDay.fromDateTime(m.sentAt)),
                    style: text.labelSmall?.copyWith(color: fg.withValues(alpha: 0.7)),
                  ),
                  if (icon != null) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message: tip,
                      child: Icon(icon,
                          size: 14,
                          color: m.status == MessageStatus.failed ||
                                  m.status == MessageStatus.noPqKeys ||
                                  m.status == MessageStatus.unreachable
                              ? scheme.error
                              : m.status == MessageStatus.read && showRead
                                  ? scheme.primary
                                  : fg.withValues(alpha: 0.7)),
                    ),
                  ],
                ],
              ),
              if (onResend != null)
                TextButton.icon(
                  onPressed: onResend,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: Text(s.sendAgain),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: fg,
                  ),
                ),
              if (m.outgoing && m.undeliveredCount > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    s.undeliveredTo(m.undeliveredCount),
                    style: text.labelSmall?.copyWith(color: scheme.error),
                  ),
                ),
            ],
          ),
        ),
        ),
      ),
    );
  }
}

class _AttachmentCard extends StatelessWidget {
  const _AttachmentCard({
    required this.att,
    required this.fg,
    this.onDownload,
    this.onOpen,
    this.onExport,
    this.onCancelUpload,
    this.onRetryUpload,
    this.onDelete,
  });

  final AttachmentRecord att;
  final Color fg;
  final VoidCallback? onDownload;
  final VoidCallback? onOpen;
  final VoidCallback? onExport;
  final VoidCallback? onCancelUpload;
  final VoidCallback? onRetryUpload;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final icon = switch (att.kind) {
      AttachmentKind.image => Icons.image_outlined,
      AttachmentKind.video => Icons.videocam_outlined,
      AttachmentKind.file => Icons.insert_drive_file_outlined,
    };
    final state = att.transferState;
    final isUploading = att.outgoing &&
        (state == AttachmentTransferState.preparing ||
            state == AttachmentTransferState.uploading ||
            state == AttachmentTransferState.uploaded);
    final isWaitingForNetwork = isUploading &&
        (att.errorCode == 'network' || att.errorCode == 'complete_pending');
    final isDownloading =
        !att.outgoing && state == AttachmentTransferState.downloading;
    final isTerminalUploadFail = att.outgoing &&
        (state == AttachmentTransferState.cancelled ||
            (state == AttachmentTransferState.failed &&
                (att.errorCode == 'attachment_too_large' ||
                    att.errorCode == 'quota_exceeded' ||
                    att.errorCode == 'local_file_missing')));

    return InkWell(
      onTap: att.isReadyLocally ? onOpen : null,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, color: fg),
                const SizedBox(width: 8),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        att.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.bodyMedium?.copyWith(
                          color: fg,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        _formatBytes(att.size),
                        style: text.labelSmall
                            ?.copyWith(color: fg.withValues(alpha: 0.75)),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (isUploading || isDownloading) ...[
              const SizedBox(height: 6),
              LinearProgressIndicator(value: att.progress),
              const SizedBox(height: 2),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    isWaitingForNetwork
                        ? s.waitingForNetwork
                        : isUploading
                            ? s.uploadingAttachment
                            : s.downloadingAttachment,
                    style: text.labelSmall?.copyWith(color: fg),
                  ),
                  if (isUploading && onCancelUpload != null) ...[
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: onCancelUpload,
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        foregroundColor: fg,
                      ),
                      child: Text(s.cancel),
                    ),
                  ],
                ],
              ),
            ] else if (state == AttachmentTransferState.expired) ...[
              const SizedBox(height: 4),
              Text(
                s.attachmentExpired,
                style: text.labelSmall?.copyWith(color: scheme.error),
              ),
            ] else if (state == AttachmentTransferState.corrupted) ...[
              const SizedBox(height: 4),
              Text(
                s.attachmentCorrupted,
                style: text.labelSmall?.copyWith(color: scheme.error),
              ),
            ] else if (att.outgoing &&
                (state == AttachmentTransferState.failed ||
                    state == AttachmentTransferState.cancelled)) ...[
              const SizedBox(height: 4),
              if (att.errorCode == 'attachment_too_large')
                Text(s.errAttachmentTooLarge,
                    style: text.labelSmall?.copyWith(color: scheme.error))
              else if (att.errorCode == 'quota_exceeded')
                Text(s.errQuotaExceeded,
                    style: text.labelSmall?.copyWith(color: scheme.error)),
              Wrap(
                spacing: 4,
                children: [
                  if (!isTerminalUploadFail && onRetryUpload != null)
                    TextButton.icon(
                      onPressed: onRetryUpload,
                      icon: const Icon(Icons.refresh, size: 16),
                      label: Text(s.sendAgain),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        foregroundColor: fg,
                      ),
                    ),
                  if (onDelete != null)
                    TextButton.icon(
                      onPressed: onDelete,
                      icon: const Icon(Icons.delete_outline, size: 16),
                      label: Text(s.deleteMessage),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        foregroundColor: scheme.error,
                      ),
                    ),
                ],
              ),
            ] else if (!att.outgoing &&
                (state == AttachmentTransferState.remote ||
                    state == AttachmentTransferState.failed)) ...[
              const SizedBox(height: 4),
              if (state == AttachmentTransferState.failed)
                Text(
                  att.errorCode == 'disk_full'
                      ? s.errDiskFull
                      : s.errNetwork,
                  style: text.labelSmall?.copyWith(color: scheme.error),
                ),
              if (onDownload != null)
                TextButton.icon(
                  onPressed: onDownload,
                  icon: const Icon(Icons.download, size: 16),
                  label: Text(state == AttachmentTransferState.failed
                      ? s.attachmentRetry
                      : s.downloadAttachment),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: fg,
                  ),
                ),
            ] else if (att.isReadyLocally &&
                att.kind == AttachmentKind.file) ...[
              const SizedBox(height: 4),
              Wrap(
                spacing: 4,
                children: [
                  if (onOpen != null &&
                      AttachmentOpenPolicy.canOpenExternally(att.displayName))
                    TextButton.icon(
                      onPressed: onOpen,
                      icon: const Icon(Icons.open_in_new, size: 16),
                      label: Text(s.attachmentOpenIn),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        foregroundColor: fg,
                      ),
                    ),
                  if (onExport != null)
                    TextButton.icon(
                      onPressed: onExport,
                      icon: const Icon(Icons.share_outlined, size: 16),
                      label: Text(s.attachmentShareExport),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        foregroundColor: fg,
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

String _guessMime(String name, AttachmentKind kind) {
  final ext = p.extension(name).toLowerCase();
  return switch (ext) {
    '.jpg' || '.jpeg' => 'image/jpeg',
    '.png' => 'image/png',
    '.webp' => 'image/webp',
    '.gif' => 'image/gif',
    '.heic' => 'image/heic',
    '.mp4' => 'video/mp4',
    '.mov' => 'video/quicktime',
    '.webm' => 'video/webm',
    '.pdf' => 'application/pdf',
    '.txt' => 'text/plain',
    '.zip' => 'application/zip',
    _ => switch (kind) {
        AttachmentKind.image => 'image/jpeg',
        AttachmentKind.video => 'video/mp4',
        AttachmentKind.file => 'application/octet-stream',
      },
  };
}
