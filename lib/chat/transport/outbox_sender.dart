import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;

import '../../api/api_client.dart';
import '../../util/work_loop.dart';
import '../chat_repository.dart';
import '../codec/payload_codec.dart';

/// Sends prepared envelopes from the outbox (`POST /v1/envelopes`), oldest
/// first, each retried with the same bytes and `client_message_id` until the
/// server takes or refuses it. What the envelope carries is not its concern:
/// rows are queued by the domain layer, and [onMismatchedDevices] decides
/// what a refused device set means for them.
class OutboxSender {
  OutboxSender({
    required this.api,
    required this.repo,
    required this.onMismatchedDevices,
    this.beforeFlush,
    this.onStaleGroupVersion,
    this.onSessionLost,
    bool Function()? stopped,
  }) : _stopped = stopped ?? (() => false);

  final ApiClient api;
  final ChatRepository repo;
  final Future<void> Function()? onSessionLost;

  /// Optional hook run after the first outbox pass to encrypt and enqueue any
  /// pending messages that were queued offline before a session existed.
  /// Returns `true` if any message remained unencrypted due to a transient
  /// error and requires a retry.
  final Future<bool> Function()? beforeFlush;

  /// The envelope was encrypted for a device set the recipient no longer
  /// has. Called once per such entry, which is still in the outbox; the
  /// outbox is read again afterwards (the handler may remove other rows).
  final Future<void> Function(OutboxEntry e) onMismatchedDevices;

  /// A group message was rejected with `stale_group_version`: sync `/state`,
  /// handle events (SKDM / rotation), replace the outbox entry with a new
  /// `client_message_id` and updated ciphertext. Returns true if re-queued.
  final Future<bool> Function(OutboxEntry e)? onStaleGroupVersion;
  final bool Function() _stopped;

  late final _loop = WorkLoop<void>(_flush,
      initial: null, combine: (_, _) {}, stopped: () => _disposed || _stopped());
  Timer? _retry;
  int _retryDelay = 2;
  bool _disposed = false;

  /// Current back-off before the next automatic retry, in seconds.
  int get retryDelaySeconds => _retryDelay;

  /// Whether an automatic retry is scheduled.
  bool get retryScheduled => _retry?.isActive ?? false;

  void dispose() {
    _disposed = true;
    _retry?.cancel();
  }

  /// Sends everything in the outbox. Safe to call any time: one run at a
  /// time, and a call during a run (a row queued after the run read the
  /// outbox) makes it read the outbox again. Completes when the outbox was
  /// read with nothing new queued since. Network failures schedule a retry.
  Future<void> flush() => _loop.run();

  static const _maxStaleRetries = 5;

  /// Persists across flush retries so a permanently stale group entry cannot
  /// loop forever and block the rest of the outbox.
  final _staleAttempts = <String, int>{};

  Future<void> _flush() async {
    var prepared = false;
    var pendingRetry = false;
    while (!_disposed && !_stopped()) {
      final pass = await _sendOutboxPass();
      if (pass == _PassResult.stop) return;
      if (pass == _PassResult.requeued) continue;

      if (!prepared && beforeFlush != null) {
        prepared = true;
        try {
          pendingRetry = await beforeFlush!();
        } on ApiException catch (err) {
          if (err.isSessionTerminal) {
            await onSessionLost?.call();
            return;
          }
          if (err.isUpdateRequired) {
            // Keep pending messages queued for the updated app without retries.
            return;
          }
          pendingRetry = true;
        } on SessionReplacedException catch (err) {
          if (!err.hasSession) return;
          pendingRetry = true;
        } on NetworkException {
          pendingRetry = true;
        } on Object catch (err, st) {
          if (kDebugMode) {
            debugPrint('OutboxSender.beforeFlush failed: $err\n$st');
          }
        }
        if ((await repo.outbox()).isNotEmpty) continue;
      }

      if (pendingRetry) _scheduleRetry();
      break;
    }
  }

  /// Sends all currently encrypted rows in `outbox`. Returns
  /// [_PassResult.requeued] when the outbox snapshot must be re-read,
  /// [_PassResult.stop] when the flush must abort (terminal session, update
  /// required, transient network/server backoff, or disposed), or
  /// [_PassResult.done] when the current snapshot finished cleanly.
  Future<_PassResult> _sendOutboxPass() async {
    for (final e in await repo.outbox()) {
      if (_disposed || _stopped()) return _PassResult.stop;
      try {
        if (e.isGroup) {
          final resp = await api.authPost('/v1/groups/${e.groupId}/messages', {
            'version': EnvelopeFormat.version,
            'client_message_id': e.clientMessageId,
            'group_version': e.groupVersion,
            'ciphertext': base64Encode(e.ciphertext),
            if (e.attachmentIds.isNotEmpty) 'attachment_ids': e.attachmentIds,
          });
          final undelivered =
              (resp['undelivered_user_ids'] as List? ?? const []).length;
          await repo.finishOutbox(e, MessageStatus.sent,
              undeliveredCount: undelivered);
          _staleAttempts.remove(e.messageId);
        } else {
          final List<Map<String, dynamic>> messages;
          if (e.deviceId == OutboxEntry.multiDeviceSentinel) {
            messages = (jsonDecode(utf8.decode(e.ciphertext)) as List)
                .cast<Map<String, dynamic>>();
          } else {
            messages = [
              {
                'device_id': e.deviceId,
                'ciphertext': base64Encode(e.ciphertext),
              }
            ];
          }
          await api.authPost('/v1/envelopes', {
            'version': EnvelopeFormat.version,
            'client_message_id': e.clientMessageId,
            'recipient_user_id': e.peer,
            'messages': messages,
            if (e.attachmentIds.isNotEmpty) 'attachment_ids': e.attachmentIds,
            if (e.silent) 'silent': true,
          });
          await repo.finishOutbox(e, MessageStatus.sent);
        }
        _retryDelay = 2;
      } on ApiException catch (err) {
        if (err.isSessionTerminal) {
          await onSessionLost?.call();
          return _PassResult.stop;
        }
        switch (err.code) {
          case 'mismatched_devices':
            await onMismatchedDevices(e);
            // It may have taken other rows out of the outbox (all envelopes
            // to the same peer): read the outbox again instead of sending
            // the rest of this snapshot.
            return _PassResult.requeued;
          case 'stale_group_version'
              when e.isGroup && onStaleGroupVersion != null:
            final count = (_staleAttempts[e.messageId] ?? 0) + 1;
            _staleAttempts[e.messageId] = count;
            if (count > _maxStaleRetries) {
              _staleAttempts.remove(e.messageId);
              await repo.finishOutbox(e, MessageStatus.failed);
              continue;
            }
            try {
              if (await onStaleGroupVersion!(e)) {
                return _PassResult.requeued;
              }
              _staleAttempts.remove(e.messageId);
            } on ApiException catch (e2) {
              if (e2.isSessionTerminal) {
                await onSessionLost?.call();
                return _PassResult.stop;
              }
              if (e2.isUpdateRequired) return _PassResult.stop;
              _scheduleRetry();
              return _PassResult.stop;
            } on SessionReplacedException catch (e2) {
              if (e2.hasSession) _scheduleRetry();
              return _PassResult.stop;
            } on Object {
              // NetworkException, SendBlocked('stale_group_version'),
              // SignalProtocolException, DatabaseException, …: keep
              // _staleAttempts and schedule retry.
              _scheduleRetry();
              return _PassResult.stop;
            }
          case 'rate_limited' || 'recipient_queue_full' || 'internal':
            _scheduleRetry();
            return _PassResult.stop;
          case 'client_update_required':
            // This app version is refused (the app shows "update the app"):
            // keep the envelope queued for the updated app.
            return _PassResult.stop;
          case 'attachment_not_ready':
            developer.log(
              'Client error: attachment_not_ready for message ${e.messageId}',
              name: 'OutboxSender',
            );
            _staleAttempts.remove(e.messageId);
            await repo.updateAttachment(e.messageId, {
              'transfer_state': AttachmentTransferState.failed.name,
              'error_code': 'attachment_not_ready',
            });
            await repo.finishOutbox(e, MessageStatus.failed);
          default:
            // not_a_contact, group_closed, group_not_found,
            // envelope_too_large, retry_window_expired, …:
            // retrying the same bytes cannot succeed.
            _staleAttempts.remove(e.messageId);
            await repo.finishOutbox(e, MessageStatus.failed);
        }
      } on SessionReplacedException catch (err) {
        if (err.hasSession) _scheduleRetry();
        return _PassResult.stop;
      } on NetworkException {
        _scheduleRetry();
        return _PassResult.stop;
      }
    }
    return _PassResult.done;
  }

  /// Schedules an exponential backoff retry if one is not already active.
  /// Used when a background attachment upload hits a transient error so it
  /// retries on the shared backoff schedule instead of looping immediately.
  void scheduleRetry() => _scheduleRetry();

  void _scheduleRetry() {
    if (_disposed || (_retry?.isActive ?? false)) return;
    _retry = Timer(Duration(seconds: _retryDelay), () => unawaited(
        flush().catchError((Object _) {})));
    _retryDelay = (_retryDelay * 2).clamp(2, 60);
  }
}

enum _PassResult { done, requeued, stop }
