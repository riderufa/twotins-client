import 'dart:convert';

import '../../api/api_client.dart';
import '../../util/work_loop.dart';
import '../chat_repository.dart';
import 'api_guard.dart';

/// Fetches `/v1/inbox` page by page, hands each new direct envelope to
/// [handleDirect] and ACKs what is durably stored. Envelopes already handled
/// (an ACK was lost) are skipped by id; kinds the client does not process yet
/// (group traffic) are parked in `pending_envelopes` and ACKed. A
/// `key_change` entry (a contact replaced their device, Б-18) goes to
/// [onKeyChange] and is ACKed.
///
/// An error from [handleDirect] ends the run without ACKing that envelope (it
/// is redelivered); envelopes before it on the page are ACKed best-effort.
class InboxReceiver {
  InboxReceiver({
    required this.api,
    required this.repo,
    required this.guard,
    required this.handleDirect,
    required this.onKeyChange,
    this.handleGroupEvent,
    this.handleGroupMessage,
    this.handleAccountDeleted,
    this.drainParked,
    this.drainDeferred,
    this.drainPendingGroupMessages,
    this.ensureBlocksSynced,
    this.onRunEnd,
    bool Function()? stopped,
  }) : _stopped = stopped ?? (() => false);

  final ApiClient api;
  final ChatRepository repo;
  final ApiGuard guard;

  /// Decrypts and stores one direct envelope, adding what it changed to the
  /// run's changes (published when the run ends, also after an error).
  /// Returns whether it added a visible message.
  final Future<bool> Function(Map<String, dynamic> env, ChatChanges changes)
      handleDirect;

  /// A contact ([userId]) replaced their device: re-read them from the server.
  /// Called at most once per contact and page; must be idempotent (a repeat
  /// after a lost ACK changes nothing).
  final Future<void> Function(String userId) onKeyChange;

  /// Applies a `group_event` membership record from `/v1/inbox`.
  final Future<void> Function(Map<String, dynamic> env, ChatChanges changes)?
      handleGroupEvent;

  /// Decrypts and stores a `group_message` envelope from `/v1/inbox`.
  /// Returns whether it added a visible message.
  final Future<bool> Function(Map<String, dynamic> env, ChatChanges changes)?
      handleGroupMessage;

  /// Applies an `account_deleted` entry from `/v1/inbox` (idempotent, persisted
  /// before ACK).
  final Future<void> Function(Map<String, dynamic> env, ChatChanges changes)?
      handleAccountDeleted;

  /// Drains any `group_event` / `group_message` entries parked in
  /// `pending_envelopes`. Returns number of new visible messages.
  final Future<int> Function(ChatChanges changes)? drainParked;

  /// Opens (or gives up) envelopes kept under a key the user has since
  /// confirmed or rejected, e.g. after a crash between the confirmation and
  /// opening them. Returns number of new visible messages.
  final Future<int> Function(ChatChanges changes)? drainDeferred;

  /// Re-attempts decryption of all deferred `group_pending_messages` (e.g.
  /// after a crash or error between SKDM commit and draining).
  final Future<int> Function(ChatChanges changes)? drainPendingGroupMessages;

  /// Ensures the block list has been fetched at least once for this database
  /// before any incoming envelopes are processed. When it returns `false`,
  /// this fetch pass aborts without reading or ACKing `/v1/inbox`.
  final Future<bool> Function()? ensureBlocksSynced;

  /// Called after every pass, also after an error.
  final void Function()? onRunEnd;
  final bool Function() _stopped;

  late final _loop = WorkLoop<int>(_fetch,
      initial: 0, combine: (a, b) => a + b, stopped: () => _disposed || _stopped());
  bool _disposed = false;

  void dispose() => _disposed = true;

  /// One run at a time: a call during a run (an inbox signal for an envelope
  /// that may have reached the server after the run asked for its page) makes
  /// the run fetch again once it is done. Returns the number of new visible
  /// messages over all passes of the run, so every caller that joined it gets
  /// the same total. Errors (including the session-lost handling of
  /// [ApiGuard]) reach every caller of the run.
  Future<int> fetch() => _loop.run();

  Future<int> _fetch() => guard(() async {
        if (ensureBlocksSynced != null && !await ensureBlocksSynced!()) {
          return 0;
        }
        var received = 0;
        final changes = ChatChanges();
        String? cursor;
        try {
          if (drainParked != null) {
            received += await drainParked!(changes);
          }
          if (drainDeferred != null) {
            received += await drainDeferred!(changes);
          }
          while (!_disposed && !_stopped()) {
            final page = await api.authGet(
                '/v1/inbox?limit=100${cursor == null ? '' : '&cursor=$cursor'}');
            final ack = <String>[];
            final reread = <String>{}; // contacts re-read for key_change
            try {
              for (final env
                  in (page['envelopes'] as List).cast<Map<String, dynamic>>()) {
                final id = env['envelope_id'] as String;
                final kind = env['kind'] as String? ?? '';
                switch (kind) {
                  case 'direct':
                    if (!await repo.seen(id)) {
                      if (await handleDirect(env, changes)) received++;
                    }
                  case 'key_change':
                    // Handled like the `identity_changed` signal; the entry's
                    // device list may be outdated, so the contact is re-read.
                    final change = env['key_change'] as Map<String, dynamic>?;
                    final user = change?['user_id'] as String? ??
                        env['sender_user_id'] as String;
                    if (reread.add(user)) await onKeyChange(user);
                  case 'group_event' when handleGroupEvent != null:
                    if (!await repo.seen(id)) {
                      await handleGroupEvent!(env, changes);
                    }
                  case 'group_message' when handleGroupMessage != null:
                    if (!await repo.seen(id)) {
                      if (await handleGroupMessage!(env, changes)) received++;
                    }
                  case 'account_deleted' when handleAccountDeleted != null:
                    if (!await repo.seen(id)) {
                      await handleAccountDeleted!(env, changes);
                    }
                  default:
                    // Park non-direct (e.g. group) envelopes locally and ACK
                    // so they don't clog the server queue or get re-downloaded
                    // on every fetch.
                    await repo.parkEnvelope(repo.db, id, kind, jsonEncode(env));
                }
                ack.add(id);
              }
            } on Object {
              // Best-effort ACK of envelopes already durably stored before the
              // failure.
              if (ack.isNotEmpty) {
                try {
                  await api.authPost('/v1/inbox/ack', {'envelope_ids': ack});
                } on Object {
                  // Keep original error.
                }
              }
              rethrow;
            }
            if (ack.isNotEmpty) {
              await api.authPost('/v1/inbox/ack', {'envelope_ids': ack});
            }
            if (page['has_more'] != true) break;
            cursor = page['next_cursor'] as String?;
          }
          if (drainPendingGroupMessages != null && !_disposed && !_stopped()) {
            received += await drainPendingGroupMessages!(changes);
          }
          return received;
        } finally {
          repo.publish(changes);
          onRunEnd?.call();
        }
      });
}
