import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;

import '../api/api_client.dart';
import '../crypto/native/api/signal.dart' as native show safetyNumber,
    compareSafetyNumber;
import '../crypto/native/api/signal.dart' show SafetyNumber;
import '../crypto/prekey_maintainer.dart';
import '../crypto/signal_errors.dart';
import '../crypto/signal_store.dart';
import 'attachments/attachment_service.dart';
import 'attachments/attachment_storage.dart';
import 'chat_repository.dart';
import 'codec/payload_codec.dart';
import 'safety_code.dart';
import 'domain/block_service.dart';
import 'domain/contact_service.dart';
import 'domain/group_service.dart';
import 'domain/incoming.dart';
import 'domain/message_service.dart';
import 'domain/outgoing.dart';
import 'domain/read_receipts.dart';
import 'domain/report_service.dart';
import 'domain/review_samples.dart';
import 'session/session_service.dart';
import 'transport/api_guard.dart';
import 'transport/inbox_receiver.dart';
import 'transport/outbox_sender.dart';

export 'attachments/attachment_service.dart'
    show
        AttachmentCancelledException,
        AttachmentCorruptedException,
        AttachmentDiskSpaceException,
        AttachmentDisposedException,
        AttachmentIoException,
        AttachmentService,
        AttachmentTooLargeException;
export 'attachments/attachment_storage.dart' show AttachmentStorage;
export 'domain/contact_service.dart' show Invite, InviteCode;
export 'domain/message_service.dart' show SendBlocked;
export 'domain/report_service.dart'
    show
        ReportMessageItem,
        ReportReason,
        ReportResult,
        ReportSubmission,
        isValidReportMessageId,
        maxReportCommentChars,
        maxReportMessageChars,
        maxReportMessages,
        truncateUnicode;
export '../crypto/native/api/signal.dart' show SafetyNumber;
export 'safety_code.dart';

/// 1:1 messaging for this device, the entry point for the UI and providers.
/// A thin facade over the layers (see `README.md`, "Layers"):
/// - transport: [OutboxSender] (outbox, retries), [InboxReceiver] (inbox, ACK);
/// - sessions: [SessionService] (libsignal over [SignalStore]: PQXDH + SPQR);
/// - codec: [EnvelopeFormat] (envelope version 2), [PayloadCodec] (JSON);
/// - domain: [ContactService], [MessageService], [ReadReceipts],
///   [IncomingProcessor], and [Outgoing], the one send path they share.
///
/// Everything is end-to-end encrypted; the server only sees ciphertext.
class Messenger {
  Messenger({
    required ApiClient api,
    required this.repo,
    required this.store,
    required this.userId,
    required this.deviceId,
    bool readReceiptsEnabled = true,
    Future<void> Function(bool enabled)? onReadReceiptsChanged,
    this.onSessionLost,
    this.prekeys,
    AttachmentStorage? attachmentStorage,
    AttachmentService? attachments,
    DateTime Function()? clock,
  }) : api = api.forAccount(userId) {
    final guard = ApiGuard(onSessionLost);
    this.attachments = attachments ??
        (attachmentStorage == null
            ? null
            : AttachmentService(
                api: this.api,
                repo: repo,
                guard: guard,
                storage: attachmentStorage,
                clock: clock,
              ));
    contacts = ContactService(
        api: this.api,
        repo: repo,
        guard: guard,
        onTrustRestored: (peer) =>
            unawaited(_queueTrustWork(peer).catchError((Object _) {})));
    sessions = SessionService(store: store, api: this.api, guard: guard);
    outgoing = Outgoing(repo: repo, sessions: sessions, contacts: contacts);
    groups = GroupService(
      api: this.api,
      repo: repo,
      guard: guard,
      sessions: sessions,
      contacts: contacts,
      outgoing: outgoing,
      store: store,
      userId: userId,
      attachments: this.attachments,
      onAttachmentReceived: this.attachments?.maybeAutoDownload,
      onBackgroundUploadDone: _kickOutbox,
      onBackgroundUploadRetry: () => outbox.scheduleRetry(),
      stopped: () => _disposed,
      clock: clock,
    );
    outbox = OutboxSender(
      api: this.api,
      repo: repo,
      onSessionLost: onSessionLost,
      beforeFlush: _preparePending,
      onMismatchedDevices: (e) => outgoing.onMismatchedDevices(e),
      onStaleGroupVersion: groups.onStaleGroupVersion,
      stopped: () => _disposed,
    );
    messages = MessageService(
      repo: repo,
      outgoing: outgoing,
      attachments: this.attachments,
      onBackgroundUploadDone: _kickOutbox,
      onBackgroundUploadRetry: () => outbox.scheduleRetry(),
      stopped: () => _disposed,
      clock: clock,
    );
    receipts = ReadReceipts(
      repo: repo,
      outgoing: outgoing,
      flush: _kickOutbox,
      enabled: readReceiptsEnabled,
      onChanged: onReadReceiptsChanged,
      stopped: () => _disposed,
      clock: clock,
    );
    incoming = IncomingProcessor(
      repo: repo,
      contacts: contacts,
      sessions: sessions,
      messages: messages,
      receipts: receipts,
      onSkdmReceived: groups.drainPendingGroupMessages,
      onUnknownDirectSender: (_) => groups.syncGroups(),
      onAttachmentReceived: this.attachments?.maybeAutoDownload,
    );
    blocks = BlockService(
      api: this.api,
      repo: repo,
      guard: guard,
      onUnblocked: _onUnblocked,
    );
    reports = ReportService(api: this.api, guard: guard);
    reviewSamples = ReviewSamplesService(
      api: this.api,
      repo: repo,
      guard: guard,
      clock: clock,
    );
    inbox = InboxReceiver(
      api: this.api,
      repo: repo,
      guard: guard,
      handleDirect: incoming.handle,
      handleGroupEvent: groups.handleGroupEvent,
      handleGroupMessage: groups.handleGroupMessage,
      handleAccountDeleted: _handleAccountDeleted,
      drainParked: groups.drainParkedGroupEnvelopes,
      drainDeferred: incoming.drainDeferred,
      drainPendingGroupMessages: groups.drainAllPendingGroupMessages,
      ensureBlocksSynced: blocks.ensureSynced,
      // A key other than the verified one pauses sending and shows the
      // warning (ContactService.refresh → ChatRepository.upsertContact).
      onKeyChange: (user) async => contacts.refresh(user),
      // Replenish prekeys after a PreKey message used one (in the
      // background, never delays receiving).
      onRunEnd: () {
        if (incoming.takePreKeyUsed()) prekeys?.refreshAfterPreKey();
      },
      stopped: () => _disposed,
    );
  }

  final ApiClient api;
  final ChatRepository repo;
  final SignalStore store;
  final String userId;
  final String deviceId;
  final Future<void> Function()? onSessionLost;
  final PrekeyMaintainer? prekeys;

  late final ContactService contacts;
  late final GroupService groups;
  late final SessionService sessions;
  late final OutboxSender outbox;
  late final InboxReceiver inbox;
  late final Outgoing outgoing;
  late final MessageService messages;
  late final ReadReceipts receipts;
  late final IncomingProcessor incoming;
  late final BlockService blocks;
  late final ReportService reports;
  late final ReviewSamplesService reviewSamples;
  late final AttachmentService? attachments;

  /// Envelope (ciphertext format) version: 2 = libsignal with PQXDH.
  static const envelopeVersion = EnvelopeFormat.version;

  bool _disposed = false;

  /// Work after a trust change (a confirmation, a rejection, or a report
  /// that restored trust): kept envelopes settled, held messages sent; runs
  /// one at a time, in order.
  Future<void> _trustWork = Future.value();

  /// Completes when the background work started so far by trust changes is
  /// done (for tests and orderly shutdown).
  Future<void> get trustWorkDone => _trustWork;

  /// Runs [_afterTrustChange] for [peer] after the trust work queued before
  /// it (one at a time); the returned future fails if this run fails, the
  /// queue goes on.
  Future<void> _queueTrustWork(String peer) {
    final run = _trustWork.then((_) => _afterTrustChange(peer));
    _trustWork = run.catchError((Object _) {});
    return run;
  }

  void dispose() {
    _disposed = true;
    attachments?.dispose();
    outbox.dispose();
    inbox.dispose();
  }

  void _kickOutbox() => unawaited(flushOutbox().catchError((Object _) {}));

  Future<void> _onUnblocked(String userId) async {
    final changes = ChatChanges();
    try {
      await incoming.drainDeferred(changes, only: userId);
    } finally {
      repo.publish(changes);
    }
    await groups.syncGroupInvites();
  }

  Future<void> _handleAccountDeleted(
      Map<String, dynamic> env, ChatChanges changes) async {
    final envelopeId = env['envelope_id'] as String;
    final details = (env['account_deleted'] as Map?)?.cast<String, dynamic>();
    final deletedUserId =
        details?['user_id'] as String? ?? env['sender_user_id'] as String?;
    var removedBlock = false;
    await repo.write(into: changes, (w) async {
      await repo.markSeen(w.t, envelopeId);
      if (deletedUserId != null && deletedUserId.isNotEmpty) {
        await repo.markContactDeleted(w, deletedUserId);
        removedBlock = await repo.removeBlockedUserIn(w, deletedUserId);
      }
    });
    if (removedBlock) blocks.noteLocalMutation();
  }

  /// Maximum number of conversations prepared concurrently in [_preparePending]
  /// so key claims and SKDM distributions do not burst and trigger `rate_limited`.
  static const int _maxConcurrentPrepare = 4;

  /// Waits for any in-flight background attachment uploads (and the outbox
  /// flushes they trigger) to settle. Intended for tests and orderly shutdown.
  Future<void> waitForBackgroundUploads() async {
    final att = attachments;
    if (att == null) return;
    while (!_disposed) {
      await att.waitForActiveUploads();
      await flushOutbox();
      // If flushOutbox() started another background upload (e.g. second
      // consecutive offline attachment), loop until none remain active.
      var anyActive = false;
      for (final u in await repo.pendingUploadAttachments()) {
        if (att.isUploading(u.messageId)) {
          anyActive = true;
          break;
        }
      }
      if (!anyActive) break;
    }
  }

  Future<bool> _preparePending() async {
    var needsRetry = false;
    ApiException? fatal;

    final tasks = <Future<void> Function()>[];
    for (final peer in await repo.peersWithUnencryptedPending()) {
      tasks.add(() async {
        if (_disposed) return;
        try {
          if (await messages.preparePending(peer)) needsRetry = true;
        } on ApiException catch (e) {
          if (e.isSessionTerminal || e.isUpdateRequired) {
            fatal ??= e;
            return;
          }
          if (kDebugMode) {
            debugPrint('preparePending($peer) ApiException: $e');
          }
        } on Object catch (e, st) {
          if (kDebugMode) {
            debugPrint('preparePending($peer) unexpected error: $e\n$st');
          }
        }
      });
    }
    for (final gid in await repo.groupsWithUnencryptedPending()) {
      tasks.add(() async {
        if (_disposed) return;
        try {
          if (await groups.preparePending(gid)) needsRetry = true;
        } on ApiException catch (e) {
          if (e.isSessionTerminal || e.isUpdateRequired) {
            fatal ??= e;
            return;
          }
          if (kDebugMode) {
            debugPrint('groups.preparePending($gid) ApiException: $e');
          }
        } on Object catch (e, st) {
          if (kDebugMode) {
            debugPrint('groups.preparePending($gid) unexpected error: $e\n$st');
          }
        }
      });
    }

    if (tasks.isNotEmpty) {
      var next = 0;
      final workers = tasks.length < _maxConcurrentPrepare
          ? tasks.length
          : _maxConcurrentPrepare;
      await Future.wait([
        for (var i = 0; i < workers; i++)
          () async {
            while (next < tasks.length && !_disposed) {
              final task = tasks[next++];
              await task();
            }
          }(),
      ]);
    }
    if (fatal != null) throw fatal!;
    return needsRetry;
  }

  // ------------------------------------------------------------- settings

  bool get readReceiptsEnabled => receipts.enabled;

  Future<void> setReadReceiptsEnabled(bool enabled) =>
      receipts.setEnabled(enabled);

  // ------------------------------------------------------------- contacts

  Future<void> syncContacts() => contacts.sync();

  Future<Contact?> refreshContact(String peer) => contacts.refresh(peer);

  Future<Invite> createInvite() => contacts.createInvite();

  /// Redeems an invite: both users become contacts.
  Future<Contact> redeemInvite(String token) => contacts.redeemInvite(token);

  /// The user accepted the contact's new security key, or the device the
  /// server reported for them that was recorded for someone else
  /// ([Contact.deviceConflict]): held messages go out, encrypted for the
  /// (new) device, in order. [seen] is the contact as the user saw it when
  /// confirming; if the key, device or conflict changed since, nothing is
  /// confirmed and the result is false (the chat shows the new state).
  ///
  /// Envelopes kept under that key are opened in their places in the
  /// history ([IncomingProcessor.drainDeferred]); kept ones under another
  /// device or key become the next question. [verify]: the user compared the safety number
  /// of this key (it is marked verified in the same transaction).
  Future<bool> confirmKeyChange(String peer,
      {required Contact seen, bool verify = false}) async {
    if (!await contacts.confirmKey(peer, seen: seen, verify: verify)) {
      return false;
    }
    await _queueTrustWork(peer);
    return true;
  }

  /// The user compared the safety number of what [seen] shows (the pending
  /// key if any, else the trusted one): it is confirmed and marked verified
  /// in one transaction (see [confirmKeyChange]).
  Future<bool> verifyContact(String peer, {required Contact seen}) =>
      confirmKeyChange(peer, seen: seen, verify: true);

  /// "Don't trust": the pending key or device of [peer] (as [seen]) is
  /// rejected and remembered (see [ChatRepository.rejectKey]); envelopes
  /// kept under it become undecryptable. The contact is then re-read: if the
  /// server reports the trusted key again, held messages go out; otherwise
  /// sending stays held. Returns false if the contact changed meanwhile.
  Future<bool> rejectKeyChange(String peer, {required Contact seen}) async {
    if (!await contacts.rejectKey(peer, seen: seen)) return false;
    try {
      await contacts.refresh(peer);
    } on NetworkException {
      // Re-read on the next sync.
      return true;
    } on ApiException catch (e) {
      if (e.isSessionTerminal) rethrow;
      return true;
    }
    // The server reports the trusted key (e.g. the rejected one was a stale
    // stored key): held messages go out now. (The refresh may have queued
    // this too; runs are chained on the same queue and idempotent.)
    if ((await repo.contact(peer))?.needsConfirmation == false) {
      await _queueTrustWork(peer);
    }
    return true;
  }

  /// The safety number between this account and [c]'s shown key
  /// ([Contact.shownKey]), or null when no key is known for them.
  SafetyNumber? safetyNumber(Contact c) {
    final key = c.shownKey;
    if (key == null) return null;
    return signalCall(() => native.safetyNumber(
        localId: userId,
        localIdentityPublic: store.identityPublicKey,
        remoteId: c.userId,
        remoteIdentityPublic: key));
  }

  /// Whether [scanned] (the code on the contact's screen) matches [ours].
  /// Throws [FingerprintVersionException] / [InvalidFingerprintException]
  /// for another version or a code that is not a safety number.
  static bool compareSafetyNumber(SafetyNumber ours, Uint8List scanned) =>
      signalCall(() =>
          native.compareSafetyNumber(ours: ours.scannable, scanned: scanned));

  /// The user scanned [scannedText] from [seen]'s screen. If it matches the
  /// code of the key [seen] shows ([Contact.shownKey]), exactly that key is
  /// confirmed and marked verified, unless the contact changed meanwhile.
  Future<ScanResult> verifyScanned(Contact seen, String scannedText) async {
    final ours = safetyNumber(seen);
    final scanned = SafetyCode.decode(scannedText);
    if (ours == null || scanned == null) return ScanResult.badCode;
    final bool match;
    try {
      match = compareSafetyNumber(ours, scanned);
    } on FingerprintVersionException {
      return ScanResult.badCode;
    } on InvalidFingerprintException {
      return ScanResult.badCode;
    }
    if (!match) return ScanResult.mismatch;
    return await verifyContact(seen.userId, seen: seen)
        ? ScanResult.verified
        : ScanResult.changed;
  }

  /// After the user confirmed [peer]'s key (or the server reports the
  /// trusted key again after a rejection): kept envelopes are opened or
  /// given up, then held messages go out in order.
  Future<void> _afterTrustChange(String peer) async {
    final changes = ChatChanges();
    try {
      await incoming.drainDeferred(changes, only: peer);
    } finally {
      repo.publish(changes);
    }
    await messages.resendBlocked(peer);
    _kickOutbox();
  }

  // ------------------------------------------------------------- messages

  /// Stores the message, encrypts it into the outbox and starts sending.
  /// Returns the message id. A message to a contact whose key changed is kept
  /// as `blocked` until [confirmKeyChange].
  Future<String> sendText(String peer, String text) async {
    final id = await messages.sendText(peer, text);
    _kickOutbox();
    return id;
  }

  /// "Send again" on a held message in the chat with [peer]: the contact is
  /// re-read and the chat's held messages are queued again in order (see
  /// [MessageService.sendAgain]; a changed key or conflicting device still
  /// needs [confirmKeyChange]).
  Future<void> sendAgain(String peer) async {
    try {
      await contacts.refresh(peer);
    } on NetworkException {
      // Offline: try with what is stored.
    }
    await messages.sendAgain(peer);
    _kickOutbox();
  }

  /// Messages held because a contact had no usable device
  /// ([MessageStatus.unreachable]) are queued again, in order, after the
  /// contact is re-read (when no device was known) or its keys are claimed
  /// again. Runs on start / reconnect, back on screen and after new incoming
  /// messages; errors of one contact do not stop the others.
  Future<void> retryHeld() async {
    var any = false;
    for (final peer in await repo.peersWithUnreachable()) {
      if (_disposed) return;
      try {
        final c = await contacts.get(peer);
        if (c == null || c.isDeleted || await repo.isBlocked(repo.db, peer)) {
          continue;
        }
        if (c.deviceId == null && !c.needsConfirmation) {
          await contacts.refresh(peer);
        }
        await messages.retryUnreachable(peer);
        any = true;
      } on Object {
        // Offline or a transient error: retried on the next trigger.
      }
    }
    if (any) _kickOutbox();
  }

  /// Marks the chat with [peer] read and sends a receipt (see
  /// [ReadReceipts.markRead]).
  Future<void> markRead(String peer) => receipts.markRead(peer);

  /// Sends everything in the outbox (see [OutboxSender.flush]).
  Future<void> flushOutbox() => outbox.flush();

  /// Fetches, decrypts and stores all pending envelopes, then ACKs them
  /// (see [InboxReceiver.fetch]). Returns the number of new visible messages.
  /// New messages mean contacts are reachable again: held messages are
  /// retried ([retryHeld]).
  Future<int> fetchInbox() async {
    final n = await inbox.fetch();
    if (n > 0) await retryHeld();
    return n;
  }

  // ------------------------------------------------------------- blocks & reports

  Future<void> syncBlocks() => blocks.sync();

  Future<BlockedUser> blockUser(String userId) => blocks.block(userId);

  Future<void> unblockUser(String userId) => blocks.unblock(userId);

  Future<ReportResult> submitReport(ReportSubmission submission) =>
      reports.submit(submission);

  /// Seeds local-only sample messages and the group title for app store review
  /// accounts once per local database.
  Future<bool> seedReviewSamples() => reviewSamples.seedIfNeeded();

  // ------------------------------------------------------------- groups

  Future<GroupInfo> createGroup(String name) => groups.createGroup(name);

  Future<void> syncGroups() => groups.syncGroups();

  Future<GroupInfo?> syncGroupState(String groupId) =>
      groups.syncGroupState(groupId);

  Future<GroupInviteInfo> inviteToGroup(String groupId, String userId) =>
      groups.inviteContact(groupId, userId);

  Future<void> syncGroupInvites() => groups.syncGroupInvites();

  Future<GroupInfo?> respondGroupInvite(String inviteId,
          {required bool accept}) =>
      groups.respondInvite(inviteId, accept: accept);

  Future<void> removeGroupMember(String groupId, String userId) =>
      groups.removeMember(groupId, userId);

  Future<void> transferGroupOwner(String groupId, String userId) =>
      groups.transferOwner(groupId, userId);

  Future<void> leaveGroup(String groupId) => groups.leaveGroup(groupId);

  Future<void> closeGroup(String groupId) => groups.closeGroup(groupId);

  Future<void> markGroupRead(String groupId) =>
      groups.markGroupReadLocal(groupId);

  /// Sends an E2EE text message to [groupId] using sender keys.
  Future<String> sendGroupText(String groupId, String text) async {
    final id = await groups.sendGroupText(groupId, text);
    _kickOutbox();
    return id;
  }

  /// Renames [groupId] (owner only) via an E2EE `rename` group message.
  Future<String> renameGroup(String groupId, String newName) async {
    final id = await groups.renameGroup(groupId, newName);
    _kickOutbox();
    return id;
  }

  // ------------------------------------------------------------- attachments

  /// Encrypts, uploads, and sends an E2EE attachment in a 1:1 chat.
  Future<String> sendAttachment(
    String peer, {
    required String sourcePath,
    required String originalName,
    required String mime,
    required AttachmentKind kind,
    String? caption,
    int? width,
    int? height,
    int? durationMs,
  }) =>
      messages.sendAttachment(
        peer,
        sourcePath: sourcePath,
        originalName: originalName,
        mime: mime,
        kind: kind,
        caption: caption,
        width: width,
        height: height,
        durationMs: durationMs,
      );

  /// Encrypts, uploads, and sends an E2EE attachment in a group chat.
  Future<String> sendGroupAttachment(
    String groupId, {
    required String sourcePath,
    required String originalName,
    required String mime,
    required AttachmentKind kind,
    String? caption,
    int? width,
    int? height,
    int? durationMs,
  }) =>
      groups.sendGroupAttachment(
        groupId,
        sourcePath: sourcePath,
        originalName: originalName,
        mime: mime,
        kind: kind,
        caption: caption,
        width: width,
        height: height,
        durationMs: durationMs,
      );

  /// Resumes an interrupted attachment upload (1:1 or group) without creating
  /// a second message. When [manualRetry] is `true` (the user tapped "Send
  /// again"), transitions a non-cancelled `failed` attachment back into the
  /// queue for a new attempt.
  Future<void> retryAttachmentUpload(
    String messageId, {
    bool manualRetry = true,
  }) async {
    final msg = await repo.message(messageId);
    if (msg == null) return;
    if (msg.conversationId.startsWith('group:')) {
      final gid = msg.conversationId.substring('group:'.length);
      await groups.finishGroupAttachmentSend(
        gid,
        messageId,
        manualRetry: manualRetry,
      );
    } else if (msg.conversationId.startsWith('direct:')) {
      final peer = msg.conversationId.substring('direct:'.length);
      await messages.finishAttachmentSend(
        peer,
        messageId,
        manualRetry: manualRetry,
      );
    }
  }

  Future<bool> cancelAttachmentUpload(String messageId) async {
    final cancelled = await attachments?.cancelUpload(messageId) ?? false;
    if (cancelled) _kickOutbox();
    return cancelled;
  }

  Future<AttachmentRecord> downloadAttachment(String messageId) {
    final att = attachments;
    if (att == null) throw StateError('attachments not configured');
    return att.download(messageId);
  }

  Future<File> decryptAttachmentToPreview(
    String messageId, {
    bool useSanitizedName = false,
  }) {
    final att = attachments;
    if (att == null) throw StateError('attachments not configured');
    return att.decryptToPreview(messageId,
        useSanitizedName: useSanitizedName);
  }

  Future<void> deletePreviewFile(String path) async {
    await attachments?.storage.deletePreviewFile(path);
  }

  Future<void> clearExpiredPreviewCache() async {
    await attachments?.storage.clearExpiredPreviewCache();
  }

  Future<void> deleteMessage(String messageId) async {
    final att = attachments;
    if (att != null) {
      await att.deleteMessage(messageId);
    } else {
      await repo.deleteMessage(messageId);
    }
  }

  Future<void> deleteConversationMessages(String conversationId) async {
    final att = attachments;
    if (att != null) {
      await att.deleteConversationMessages(conversationId);
    } else {
      await repo.deleteConversationMessages(conversationId);
    }
  }

  /// Runs startup maintenance: clears ephemeral preview cache, removes orphan
  /// ciphertext files, and resumes interrupted uploads / downloads.
  Future<void> startupAttachmentMaintenance() async {
    final att = attachments;
    if (att == null || _disposed) return;
    await att.startupCleanup();
    await resumePendingTransfers();
  }

  /// Resumes any interrupted uploads or downloads recorded in the database.
  Future<void> resumePendingTransfers() async {
    final att = attachments;
    if (att == null || _disposed) return;
    for (final u in await repo.pendingUploadAttachments()) {
      if (_disposed) return;
      try {
        await retryAttachmentUpload(u.messageId, manualRetry: false);
      } on Object {
        // Offline or transient error: retried on next trigger or user tap.
      }
    }
    for (final d in await repo.pendingDownloadAttachments()) {
      if (_disposed) return;
      try {
        await att.download(d.messageId);
      } on Object {
        // Offline or transient error.
      }
    }
  }
}
