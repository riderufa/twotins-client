import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:uuid/uuid.dart';

import '../../api/api_client.dart';
import '../../crypto/signal_errors.dart';
import '../attachments/attachment_service.dart';
import '../chat_repository.dart';
import '../codec/payload_codec.dart';
import 'outgoing.dart';

/// Thrown by [MessageService.sendText] when the message cannot be sent right now.
class SendBlocked implements Exception {
  const SendBlocked(this.reason);
  final String reason;
}

/// Text messages of direct conversations: sending (through [Outgoing]),
/// holding and resending, and storing what arrives.
class MessageService {
  MessageService({
    required this.repo,
    required this.outgoing,
    this.attachments,
    this.onBackgroundUploadDone,
    this.onBackgroundUploadRetry,
    bool Function()? stopped,
    DateTime Function()? clock,
  })  : _stopped = stopped ?? (() => false),
        _now = clock ?? DateTime.now;

  final ChatRepository repo;
  final Outgoing outgoing;
  final AttachmentService? attachments;
  final void Function()? onBackgroundUploadDone;
  final void Function()? onBackgroundUploadRetry;
  final bool Function() _stopped;
  final DateTime Function() _now;
  static const _uuid = Uuid();

  /// Serializes everything that queues held messages again, so two runs
  /// never encrypt the same held message twice.
  Future<void> _tail = Future.value();

  /// Per-peer backoff when `/v1/keys/claim` returns `rate_limited`, so
  /// repeated flush triggers do not hammer the endpoint for the same peer.
  final _rateLimitUntil = <String, DateTime>{};
  final _rateLimitDelaySec = <String, int>{};

  void _recordRateLimit(String peer) {
    final sec = _rateLimitDelaySec[peer] ?? 2;
    _rateLimitUntil[peer] = _now().add(Duration(seconds: sec));
    _rateLimitDelaySec[peer] = (sec * 2).clamp(2, 60);
  }

  void _clearRateLimit(String peer) {
    _rateLimitUntil.remove(peer);
    _rateLimitDelaySec.remove(peer);
  }

  Future<T> _serial<T>(Future<T> Function() f) {
    final run = _tail.then((_) => f());
    _tail = run.then((_) {}, onError: (Object _) {});
    return run;
  }

  /// Stores the message and encrypts it into the outbox (the caller starts
  /// sending). Returns the message id.
  ///
  /// Held messages of the chat go first, in order: those held for lack of a
  /// device or a Kyber prekey are queued again before the new one. While one
  /// of them stays held (or a message waits for the user,
  /// [MessageStatus.blocked]), the new message waits behind it with the same
  /// status. A contact without a known device is re-read first.
  Future<String> sendText(String peer, String text) => _serial(() async {
        var contact = await repo.contact(peer);
        if (contact == null) throw const SendBlocked('not_a_contact');
        if (contact.isDeleted) throw const SendBlocked('account_deleted');
        final id = _uuid.v7();
        final msg = ChatMessage(
          id: id,
          conversationId: Conversation.directId(peer),
          outgoing: true,
          body: text,
          sentAt: _now(),
          status: MessageStatus.pending,
        );
        if (contact.needsConfirmation) {
          await repo.storeOutgoing(msg.withStatus(MessageStatus.blocked));
          return id;
        }
        if (contact.deviceId == null) {
          try {
            contact = await outgoing.contacts.refresh(peer) ?? contact;
          } on Object catch (e) {
            // Signed out: not a reason to keep retrying.
            if (e is ApiException && e.isSessionTerminal) rethrow;
            // Offline: kept and retried after the contact is re-read.
            await repo.storeOutgoing(msg.withStatus(MessageStatus.unreachable));
            return id;
          }
        }
        final d = await _drain(
          contact,
          const {
            MessageStatus.uploading,
            MessageStatus.pending,
            MessageStatus.unreachable,
            MessageStatus.noPqKeys,
          },
          deferAttachmentUpload: true,
        );
        if (d.deferredPending) {
          if (d.rateLimited) _recordRateLimit(peer);
          // Earlier pending message(s) could not claim keys due to a transient
          // error: keep this message queued behind them in strict order.
          await repo.storeOutgoing(msg.withStatus(MessageStatus.pending));
          return id;
        }
        if (d.status != MessageStatus.pending) {
          await repo.storeOutgoing(msg.withStatus(d.status));
          return id;
        }
        try {
          await _queue(msg, contact);
          _clearRateLimit(peer);
        } on Object catch (e) {
          if (_transient(e)) {
            if (e is ApiException && e.code == 'rate_limited') {
              _recordRateLimit(peer);
            }
            // Offline or transient server error while claiming keys for a new
            // session: keep the message in `pending` (without an outbox row)
            // so it is claimed, encrypted, and sent automatically on flush.
            await repo.storeOutgoing(msg.withStatus(MessageStatus.pending));
            return id;
          }
          if (e is ApiException && !e.isSessionTerminal && !e.isUpdateRequired) {
            await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
            return id;
          }
          if (e is ApiException && e.isUpdateRequired) {
            await repo.storeOutgoing(msg.withStatus(MessageStatus.pending));
            return id;
          }
          rethrow;
        }
        return id;
      });

  /// Claims keys, encrypts, and enqueues any ready outgoing
  /// [MessageStatus.pending] / [MessageStatus.uploading] messages for [peer]
  /// that have no outbox row yet. Unuploaded attachments are kicked off in the
  /// background (outside `beforeFlush` and outside [_serial]) so slow uploads
  /// never block other chats or already-ready outbox rows. Returns `true` if
  /// at least one message stayed pending due to a transient claim error and
  /// needs a later retry.
  Future<bool> preparePending(String peer) async {
    final convId = Conversation.directId(peer);
    final until = _rateLimitUntil[peer];
    if (until != null && _now().isBefore(until)) {
      return true;
    }
    final step = await _serial<_PrepareStep>(() async {
      final pending = await repo.unencryptedPending(convId);
      if (pending.isEmpty) {
        _clearRateLimit(peer);
        return const _PrepareStep.done();
      }
      final innerUntil = _rateLimitUntil[peer];
      if (innerUntil != null && _now().isBefore(innerUntil)) {
        return const _PrepareStep.retry();
      }
      var contact = await repo.contact(peer);
      if (contact == null || contact.isDeleted) {
        await _markUnencryptedPending(convId, MessageStatus.failed);
        _clearRateLimit(peer);
        return const _PrepareStep.done();
      }
      if (contact.needsConfirmation) {
        await _markUnencryptedPending(convId, MessageStatus.blocked);
        _clearRateLimit(peer);
        return const _PrepareStep.done();
      }
      if (contact.deviceId == null) {
        try {
          contact = await outgoing.contacts.refresh(peer) ?? contact;
        } on Object catch (e) {
          if (_transient(e)) {
            if (e is SessionReplacedException && !e.hasSession) {
              return const _PrepareStep.done();
            }
            if (e is ApiException && e.code == 'rate_limited') {
              _recordRateLimit(peer);
            }
            return const _PrepareStep.retry();
          }
          if (e is ApiException &&
              !e.isSessionTerminal &&
              !e.isUpdateRequired) {
            await _markUnencryptedPending(convId, MessageStatus.failed);
            _clearRateLimit(peer);
            return const _PrepareStep.done();
          }
          rethrow;
        }
        if (contact.needsConfirmation) {
          await _markUnencryptedPending(convId, MessageStatus.blocked);
          _clearRateLimit(peer);
          return const _PrepareStep.done();
        }
        if (contact.deviceId == null) {
          await _markUnencryptedPending(convId, MessageStatus.unreachable);
          _clearRateLimit(peer);
          return const _PrepareStep.done();
        }
      }
      final d = await _drain(
        contact,
        const {
          MessageStatus.uploading,
          MessageStatus.pending,
          MessageStatus.unreachable,
        },
        deferAttachmentUpload: true,
      );
      if (d.needsUploadMessageId != null) {
        return _PrepareStep.upload(d.needsUploadMessageId!);
      }
      if (d.uploadingInBackground) {
        return const _PrepareStep.done();
      }
      if (d.deferredPending) {
        if (d.rateLimited) _recordRateLimit(peer);
        return d.needsRetry
            ? const _PrepareStep.retry()
            : const _PrepareStep.done();
      }
      _clearRateLimit(peer);
      if (ChatRepository.heldStatuses.contains(d.status)) {
        await _markUnencryptedPending(convId, d.status);
      }
      return const _PrepareStep.done();
    });

    final uploadId = step.uploadMessageId;
    if (uploadId != null) {
      _startBackgroundUpload(peer, uploadId);
      return false;
    }
    return step.needsRetry;
  }

  void _startBackgroundUpload(String peer, String messageId) {
    final attSvc = attachments;
    if (attSvc == null || _stopped() || attSvc.isUploading(messageId)) return;
    unawaited(_runBackgroundUpload(peer, messageId));
  }

  Future<void> _runBackgroundUpload(String peer, String messageId) async {
    final attSvc = attachments;
    if (attSvc == null || _stopped()) return;
    try {
      await attSvc.ensureUploadedForSend(messageId);
      if (!_stopped()) onBackgroundUploadDone?.call();
    } on AttachmentDisposedException {
      return;
    } on AttachmentCancelledException {
      if (_stopped()) return;
      await _markFailedIfNotCancelled(messageId);
      onBackgroundUploadDone?.call();
    } on SessionReplacedException catch (e) {
      if (_stopped()) return;
      await _markUploadingAsPending(messageId);
      if (e.hasSession) onBackgroundUploadRetry?.call();
    } on NetworkException {
      if (_stopped()) return;
      await _markUploadingAsPending(messageId);
      onBackgroundUploadRetry?.call();
    } on Object catch (e, st) {
      if (_stopped()) return;
      if (e is ApiException && (e.isSessionTerminal || e.isUpdateRequired)) {
        return;
      }
      if (_isPermanentMessageError(e)) {
        if (kDebugMode && e is! ApiException) {
          debugPrint(
              'MessageService._runBackgroundUpload($messageId) failed: $e\n$st');
        }
        await _markFailedIfNotCancelled(messageId);
        onBackgroundUploadDone?.call();
        return;
      }
      if (kDebugMode) {
        debugPrint(
            'MessageService._runBackgroundUpload($messageId) unexpected: $e\n$st');
      }
      onBackgroundUploadRetry?.call();
    }
  }

  Future<void> _markUploadingAsPending(String messageId) =>
      repo.updateAttachmentMessageStatusIfNotCancelled(
        messageId,
        MessageStatus.pending,
        onlyFrom: const {MessageStatus.uploading},
      );

  Future<void> _markFailedIfNotCancelled(String messageId) =>
      repo.updateAttachmentMessageStatusIfNotCancelled(
        messageId,
        MessageStatus.failed,
      );

  Future<void> _markUnencryptedPending(
      String convId, MessageStatus status) async {
    for (final m in await repo.unencryptedPending(convId)) {
      if (m.attachment != null) {
        await repo.updateAttachmentMessageStatusIfNotCancelled(m.id, status);
      } else {
        await repo.storeOutgoing(m.withStatus(status));
      }
    }
  }

  /// Promotes all unqueued messages of [convId] whose status is in
  /// [allowedStatuses] to [MessageStatus.pending] so that once a blocking
  /// attachment finishes uploading in the background, `preparePending` drains
  /// all of them in strict `seq` order instead of stranding later `blocked` /
  /// `noPqKeys` rows behind it.
  Future<void> _promoteHeldForBackgroundUpload(
    String convId,
    Set<MessageStatus> allowedStatuses,
  ) async {
    for (final m in await repo.unqueued(convId)) {
      if (!allowedStatuses.contains(m.status)) break;
      if (m.status == MessageStatus.pending ||
          m.status == MessageStatus.uploading) {
        continue;
      }
      if (m.attachment != null) {
        await repo.updateAttachmentMessageStatusIfNotCancelled(
            m.id, MessageStatus.pending);
      } else {
        await repo.storeOutgoing(m.withStatus(MessageStatus.pending));
      }
    }
  }

  /// After the contact was re-read: messages held for lack of a device are
  /// queued again, in order (stops at the first one that stays held, and at
  /// a message that waits for the user). Any attachment that still needs
  /// uploading is started in the background outside [_serial].
  Future<void> retryUnreachable(String peer) async {
    final uploadId = await _serial<String?>(() async {
      final contact = await repo.contact(peer);
      if (contact == null || contact.isDeleted) return null;
      const allowed = {
        MessageStatus.unreachable,
        MessageStatus.pending,
        MessageStatus.uploading,
      };
      final d = await _drain(contact, allowed, deferAttachmentUpload: true);
      if (d.needsUploadMessageId != null || d.uploadingInBackground) {
        await _promoteHeldForBackgroundUpload(
            Conversation.directId(peer), allowed);
      }
      return d.needsUploadMessageId;
    });
    if (uploadId != null) _startBackgroundUpload(peer, uploadId);
  }

  /// "Send again" on a held message of [contact]'s chat (the user's action):
  /// all held messages of the chat are queued again in order. Messages
  /// waiting for the user are included only when nothing is left to confirm
  /// (no changed key or conflicting device); otherwise they still wait for
  /// the confirmation.
  Future<void> sendAgain(String peer) async {
    final uploadId = await _serial<String?>(() async {
      // Read here, in turn: a warning that appeared meanwhile still holds
      // the blocked messages.
      final contact = await repo.contact(peer);
      if (contact == null || contact.isDeleted) return null;
      final allowed = {
        MessageStatus.uploading,
        MessageStatus.pending,
        MessageStatus.unreachable,
        MessageStatus.noPqKeys,
        if (!contact.needsConfirmation) MessageStatus.blocked,
      };
      final d = await _drain(contact, allowed, deferAttachmentUpload: true);
      if (d.needsUploadMessageId != null || d.uploadingInBackground) {
        await _promoteHeldForBackgroundUpload(
            Conversation.directId(peer), allowed);
      }
      return d.needsUploadMessageId;
    });
    if (uploadId != null) _startBackgroundUpload(peer, uploadId);
  }

  /// After the user confirmed [peer]'s key or device: all held messages are
  /// encrypted for the (new) device, in order (nothing goes out if a new
  /// warning appeared meanwhile: `Outgoing` holds it as blocked). Any
  /// attachment that still needs uploading (or 30-day re-uploading) runs in
  /// the background outside [_serial] so other 1:1 chats are never blocked.
  Future<void> resendBlocked(String peer) async {
    final uploadId = await _serial<String?>(() async {
      final contact = await repo.contact(peer);
      if (contact == null || contact.isDeleted) return null;
      final allowed = {
        ...ChatRepository.heldStatuses,
        MessageStatus.pending,
        MessageStatus.uploading,
      };
      final d = await _drain(contact, allowed, deferAttachmentUpload: true);
      if (d.needsUploadMessageId != null || d.uploadingInBackground) {
        await _promoteHeldForBackgroundUpload(
            Conversation.directId(peer), allowed);
      }
      return d.needsUploadMessageId;
    });
    if (uploadId != null) _startBackgroundUpload(peer, uploadId);
  }

  /// Queues the unqueued messages of [contact]'s chat again in strict `seq`
  /// order, trying those in [statuses]. Stops at the first message that is not
  /// tried or stays held/failed and returns that status (the rest keep theirs,
  /// so the order holds); [MessageStatus.pending] (with `deferredPending:
  /// false`) when none is left unqueued. On a transient error while claiming
  /// keys, an unencrypted `pending`/`uploading` message stays `pending`
  /// (`deferredPending: true`), while a held message becomes
  /// [MessageStatus.unreachable].
  Future<_DrainResult> _drain(
    Contact contact,
    Set<MessageStatus> statuses, {
    bool deferAttachmentUpload = false,
  }) async {
    for (final held in await repo.unqueued(Conversation.directId(contact.userId))) {
      if (!statuses.contains(held.status)) {
        if (held.status == MessageStatus.pending ||
            held.status == MessageStatus.uploading) {
          return const _DrainResult(MessageStatus.pending,
              deferredPending: true);
        }
        return _DrainResult(held.status);
      }
      if (deferAttachmentUpload && held.attachment != null) {
        final att = held.attachment!;
        if (att.transferState == AttachmentTransferState.cancelled) {
          await repo.storeOutgoing(held.withStatus(MessageStatus.failed));
          continue;
        }
        final attSvc = attachments;
        if (attSvc != null && attSvc.isUploading(held.id)) {
          return const _DrainResult(
            MessageStatus.pending,
            deferredPending: true,
            uploadingInBackground: true,
          );
        }
        if (attSvc != null && attSvc.needsUpload(att)) {
          return _DrainResult(
            MessageStatus.pending,
            deferredPending: true,
            needsUploadMessageId: held.id,
          );
        }
      }
      final MessageStatus s;
      try {
        s = await _queue(held, contact);
      } on AttachmentCancelledException {
        if (held.status != MessageStatus.failed) {
          await repo.storeOutgoing(held.withStatus(MessageStatus.failed));
        }
        continue;
      } on Object catch (e, st) {
        if (_transient(e)) {
          if (held.status == MessageStatus.pending ||
              held.status == MessageStatus.uploading) {
            if (held.status == MessageStatus.uploading) {
              await _markUploadingAsPending(held.id);
            }
            return _DrainResult(MessageStatus.pending,
                deferredPending: true,
                needsRetry: e is! SessionReplacedException || e.hasSession,
                rateLimited: e is ApiException && e.code == 'rate_limited');
          }
          // Tried and allowed to go, but offline: retried automatically from
          // now on (also a confirmed `blocked` message).
          if (held.status != MessageStatus.unreachable) {
            if (held.attachment != null) {
              await repo.updateAttachmentMessageStatusIfNotCancelled(
                  held.id, MessageStatus.unreachable);
            } else {
              await repo
                  .storeOutgoing(held.withStatus(MessageStatus.unreachable));
            }
          }
          return const _DrainResult(MessageStatus.unreachable);
        }
        if (e is ApiException && (e.isSessionTerminal || e.isUpdateRequired)) {
          rethrow;
        }
        if (_isPermanentMessageError(e)) {
          // Permanent per-message error (e.g. not_a_contact or missing local
          // ciphertext): isolate to this message alone so healthy messages
          // behind it proceed instead of getting stuck.
          if (kDebugMode && e is! ApiException) {
            debugPrint('MessageService._drain(${held.id}) failed: $e\n$st');
          }
          if (held.attachment != null) {
            await _markFailedIfNotCancelled(held.id);
          } else {
            await repo.storeOutgoing(held.withStatus(MessageStatus.failed));
          }
          continue;
        }
        // Unexpected local/storage failure (e.g. DatabaseException): do not
        // mark a held message permanently failed; let the caller isolate it.
        rethrow;
      }
      // `failed` does not block the queue: the failed message will not be sent,
      // so subsequent messages still proceed in order.
      if (ChatRepository.heldStatuses.contains(s)) {
        return _DrainResult(s);
      }
    }
    return const _DrainResult(MessageStatus.pending);
  }

  /// Prepares, uploads, encrypts, and queues an E2EE attachment in a 1:1 chat.
  ///
  /// The message appears immediately in [MessageStatus.uploading]. The envelope
  /// is encrypted ONLY after `/complete` returns `attachment_id`. If the upload
  /// fails transiently, the message remains resumable via [retryAttachmentUpload]
  /// without creating a second message.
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
  }) async {
    final attSvc = attachments;
    if (attSvc == null) throw StateError('attachments not configured');
    final contact = await repo.contact(peer);
    if (contact == null) throw const SendBlocked('not_a_contact');
    if (contact.isDeleted) throw const SendBlocked('account_deleted');

    final msgId = await attSvc.prepareOutgoing(
      conversationId: Conversation.directId(peer),
      sourcePath: sourcePath,
      originalName: originalName,
      mime: mime,
      kind: kind,
      caption: caption,
      width: width,
      height: height,
      durationMs: durationMs,
    );
    await finishAttachmentSend(peer, msgId);
    return msgId;
  }

  /// Continues uploading (if not yet committed) and then encrypts & queues an
  /// existing outgoing 1:1 attachment message without creating a duplicate row.
  ///
  /// When [manualRetry] is `true` (user tapped "Send again"), transitions a
  /// non-cancelled `failed` attachment back to `uploading` before starting.
  /// Network errors leave the message queued in [MessageStatus.pending]
  /// (without throwing) so it is uploaded and sent automatically on flush;
  /// server/storage errors mark it `failed` immediately.
  Future<void> finishAttachmentSend(
    String peer,
    String messageId, {
    bool manualRetry = false,
  }) async {
    final attSvc = attachments;
    if (attSvc == null) throw StateError('attachments not configured');
    if (manualRetry) {
      if (!await attSvc.prepareForManualRetry(messageId)) return;
    }
    var transientDeferred = false;
    var sessionLost = false;
    try {
      try {
        await attSvc.ensureUploadedForSend(messageId);
      } on AttachmentDisposedException {
        transientDeferred = true;
        return;
      } on AttachmentCancelledException {
        rethrow;
      } on SessionReplacedException catch (e) {
        await _markUploadingAsPending(messageId);
        transientDeferred = true;
        if (e.hasSession && !_stopped()) onBackgroundUploadRetry?.call();
        return;
      } on NetworkException {
        await _markUploadingAsPending(messageId);
        transientDeferred = true;
        if (!_stopped()) onBackgroundUploadRetry?.call();
        return;
      } on Object catch (e) {
        if (e is ApiException && e.isUpdateRequired) {
          await _markUploadingAsPending(messageId);
          transientDeferred = true;
          return;
        }
        if (e is ApiException && e.isSessionTerminal) {
          sessionLost = true;
          rethrow;
        }
        await _markFailedIfNotCancelled(messageId);
        rethrow;
      }

      await _serial(() async {
        final msg = await repo.message(messageId);
        if (msg == null) return;
        if (msg.status == MessageStatus.sent ||
            msg.status == MessageStatus.read ||
            msg.attachment?.transferState == AttachmentTransferState.done ||
            msg.attachment?.transferState ==
                AttachmentTransferState.cancelled ||
            await repo.isInOutbox(messageId)) {
          return;
        }
        var contact = await repo.contact(peer);
        if (contact == null || contact.isDeleted) {
          await _markFailedIfNotCancelled(messageId);
          return;
        }
        if (contact.needsConfirmation) {
          await repo.updateAttachmentMessageStatusIfNotCancelled(
              messageId, MessageStatus.blocked);
          return;
        }
        if (contact.deviceId == null) {
          try {
            contact = await outgoing.contacts.refresh(peer) ?? contact;
          } on Object catch (e) {
            if (e is ApiException && e.isSessionTerminal) {
              sessionLost = true;
              rethrow;
            }
            await repo.updateAttachmentMessageStatusIfNotCancelled(
                messageId, MessageStatus.unreachable);
            return;
          }
        }
        final d = await _drain(
          contact,
          const {
            MessageStatus.uploading,
            MessageStatus.pending,
            MessageStatus.unreachable,
            MessageStatus.noPqKeys,
          },
          deferAttachmentUpload: true,
        );
        if (!d.deferredPending && d.status == MessageStatus.pending) {
          _clearRateLimit(peer);
        }
        // Re-read after _drain: if this message was itself queued by _drain or
        // cancelled concurrently, do not encrypt/enqueue twice!
        final latest = await repo.message(messageId);
        if (latest == null ||
            latest.status == MessageStatus.sent ||
            latest.status == MessageStatus.read ||
            latest.attachment?.transferState == AttachmentTransferState.done ||
            latest.attachment?.transferState ==
                AttachmentTransferState.cancelled ||
            await repo.isInOutbox(messageId)) {
          return;
        }
        if (d.deferredPending) {
          if (d.rateLimited) _recordRateLimit(peer);
          await repo.updateAttachmentMessageStatusIfNotCancelled(
              messageId, MessageStatus.pending);
          return;
        }
        if (d.status != MessageStatus.pending) {
          await repo.updateAttachmentMessageStatusIfNotCancelled(
              messageId, d.status);
          return;
        }
        try {
          await _queue(latest, contact);
          _clearRateLimit(peer);
        } on Object catch (e) {
          if (_transient(e) || (e is ApiException && e.isUpdateRequired)) {
            if (e is ApiException && e.code == 'rate_limited') {
              _recordRateLimit(peer);
            }
            await repo.updateAttachmentMessageStatusIfNotCancelled(
                messageId, MessageStatus.pending);
            return;
          }
          if (e is ApiException && !e.isSessionTerminal) {
            await _markFailedIfNotCancelled(messageId);
            return;
          }
          if (e is ApiException && e.isSessionTerminal) sessionLost = true;
          rethrow;
        }
      });
    } finally {
      if (!_stopped() && !transientDeferred && !sessionLost) {
        onBackgroundUploadDone?.call();
      }
    }
  }

  /// Encrypts [msg] into the outbox. Returns [MessageStatus.pending] when it
  /// was queued, otherwise the status it was stored with instead.
  ///
  /// For attachment messages, ensures the uploaded attachment has not expired
  /// (re-uploading the prepared ciphertext if it waited in a held state past
  /// the 30-day retention window) before encrypting the envelope.
  Future<MessageStatus> _queue(ChatMessage msg, Contact contact) async {
    final att = msg.attachment;
    if (att != null) {
      final attSvc = attachments;
      if (attSvc == null) {
        await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
        return MessageStatus.failed;
      }
      final AttachmentRecord fresh;
      try {
        fresh = await attSvc.ensureUploadedForSend(msg.id);
      } on ApiException catch (e) {
        if (e.isSessionTerminal || e.isUpdateRequired) rethrow;
        await _markFailedIfNotCancelled(msg.id);
        return MessageStatus.failed;
      } on AttachmentCancelledException {
        return MessageStatus.failed;
      }
      if (fresh.attachmentId == null ||
          fresh.transferState == AttachmentTransferState.cancelled) {
        return MessageStatus.failed;
      }
      final descriptor = fresh.toDescriptor();
      final payload = PayloadCodec.file(
        msg.id,
        descriptor,
        msg.sentAt,
        caption: msg.body.isEmpty ? null : msg.body,
      );
      try {
        final r = await outgoing.queue(
          contact,
          payload: payload,
          messageId: msg.id,
          attachmentIds: [descriptor.id],
          persist: (w) async {
            // Atomically verify the upload was not cancelled before committing
            // the outbox row and Signal ratchet state.
            final updated = await w.t.update(
              'attachments',
              {'transfer_state': AttachmentTransferState.done.name},
              where: 'message_id = ? AND transfer_state != ?',
              whereArgs: [msg.id, AttachmentTransferState.cancelled.name],
            );
            if (updated == 0) {
              throw AttachmentCancelledException(msg.id);
            }
            await repo.saveOutgoing(w, msg.withStatus(MessageStatus.pending));
          },
        );
        if (r.queued) return MessageStatus.pending;
        await repo.storeOutgoing(msg.withStatus(r.held!));
        return r.held!;
      } on AttachmentCancelledException {
        return MessageStatus.failed;
      } on SignalProtocolException {
        await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
        return MessageStatus.failed;
      }
    }

    try {
      final r = await outgoing.queue(
        contact,
        payload: PayloadCodec.text(msg.id, msg.body, msg.sentAt),
        messageId: msg.id,
        persist: (w) =>
            repo.saveOutgoing(w, msg.withStatus(MessageStatus.pending)),
      );
      if (r.queued) return MessageStatus.pending;
      await repo.storeOutgoing(msg.withStatus(r.held!));
      return r.held!;
    } on SignalProtocolException {
      // E.g. the bundle's key is not the contact's key: keep the text.
      await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
      return MessageStatus.failed;
    }
  }

  /// Errors after which a later key-claim or send attempt may succeed.
  static bool _transient(Object e) => isTransientApiError(e);

  /// Known permanent per-message errors that should mark only that message
  /// `failed` without stranding subsequent messages (unlike unexpected local
  /// failures such as `DatabaseException`, which must be rethrown).
  static bool _isPermanentMessageError(Object e) =>
      e is ApiException ||
      e is StateError ||
      e is SendBlocked ||
      e is SignalProtocolException ||
      e is AttachmentCancelledException ||
      e is AttachmentTooLargeException ||
      e is AttachmentIoException ||
      e is AttachmentDiskSpaceException ||
      e is AttachmentCorruptedException;

  // ------------------------------------------------------------- incoming

  /// Stores a text from [sender]. Returns whether it is new.
  Future<bool> storeText(ChatWriter w, String sender, TextPayload p,
      DateTime acceptedAt) async {
    final conversation = await repo.ensureDirect(w, sender);
    return repo.insertIncoming(
        w,
        ChatMessage(
          id: p.id,
          conversationId: conversation,
          senderUserId: sender,
          outgoing: false,
          body: p.body,
          sentAt: sentAt(p.ts, acceptedAt),
          status: MessageStatus.received,
        ));
  }

  /// Stores an incoming 1:1 attachment message and its E2EE descriptor in the
  /// same transaction as decryption (before ACK). Returns the stored
  /// [AttachmentRecord] if the message is new, or null if it was a duplicate.
  Future<AttachmentRecord?> storeFile(ChatWriter w, String sender,
      FilePayload p, DateTime acceptedAt) async {
    final conversation = await repo.ensureDirect(w, sender);
    final stored = await repo.insertIncoming(
      w,
      ChatMessage(
        id: p.id,
        conversationId: conversation,
        senderUserId: sender,
        outgoing: false,
        body: p.caption ?? '',
        sentAt: sentAt(p.ts, acceptedAt),
        status: MessageStatus.received,
      ),
    );
    if (!stored) return null;
    final d = p.attachment;
    final record = AttachmentRecord(
      messageId: p.id,
      conversationId: conversation,
      outgoing: false,
      attachmentId: d.id,
      key: d.key,
      digest: d.digest,
      size: d.size,
      paddedSize: PayloadCodec.paddedAttachmentSize(d.size),
      ciphertextSize: PayloadCodec.expectedAttachmentCiphertextSize(d.size),
      name: d.name,
      mime: d.mime,
      kind: d.kind,
      width: d.width,
      height: d.height,
      durationMs: d.durationMs,
      transferState: AttachmentTransferState.remote,
      createdAt: _now(),
    );
    await repo.saveAttachment(w, record);
    return record;
  }

  /// Unknown visible type or unsupported payload version: kept with its raw
  /// JSON so nothing is silently lost. Returns whether it is new.
  Future<bool> storeUnsupported(ChatWriter w, String sender, String envelopeId,
      UnsupportedPayload p, DateTime acceptedAt) async {
    final conversation = await repo.ensureDirect(w, sender);
    return repo.insertIncoming(
        w,
        ChatMessage(
          id: p.id ?? envelopeId,
          conversationId: conversation,
          senderUserId: sender,
          outgoing: false,
          body: p.rawJson,
          sentAt: sentAt(p.ts, acceptedAt),
          status: MessageStatus.unsupported,
        ));
  }

  /// An envelope from [sender] that could not be opened. Returns whether it
  /// is new.
  Future<bool> storeUndecryptable(ChatWriter w, String sender,
      String envelopeId, DateTime acceptedAt) async {
    final conversation = await repo.ensureDirect(w, sender);
    return repo.insertIncoming(
        w,
        ChatMessage(
          id: envelopeId,
          conversationId: conversation,
          senderUserId: sender,
          outgoing: false,
          body: '',
          sentAt: acceptedAt.toLocal(),
          status: MessageStatus.undecryptable,
        ));
  }

  /// The sender's clock, unless it is far off from when the server took the
  /// message (then the server time).
  static DateTime sentAt(Object? ts, DateTime acceptedAt) {
    if (ts is int) {
      try {
        final t = DateTime.fromMillisecondsSinceEpoch(ts);
        if (t.difference(acceptedAt).abs() < const Duration(days: 1)) return t;
      } on ArgumentError {
        // Out-of-range timestamp from peer: fall back to server time.
      }
    }
    return acceptedAt.toLocal();
  }
}

class _DrainResult {
  const _DrainResult(
    this.status, {
    this.deferredPending = false,
    this.needsRetry = true,
    this.rateLimited = false,
    this.needsUploadMessageId,
    this.uploadingInBackground = false,
  });
  final MessageStatus status;
  final bool deferredPending;
  final bool needsRetry;
  final bool rateLimited;
  final String? needsUploadMessageId;
  final bool uploadingInBackground;
}

class _PrepareStep {
  const _PrepareStep.done()
      : needsRetry = false,
        uploadMessageId = null;
  const _PrepareStep.retry()
      : needsRetry = true,
        uploadMessageId = null;
  const _PrepareStep.upload(String this.uploadMessageId) : needsRetry = false;

  final bool needsRetry;
  final String? uploadMessageId;
}
