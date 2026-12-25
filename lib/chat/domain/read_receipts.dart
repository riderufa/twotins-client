import '../../util/work_loop.dart';
import '../chat_repository.dart';
import '../codec/payload_codec.dart';
import 'message_service.dart';
import 'outgoing.dart';

/// Read receipts: marking a chat read (and telling the contact through
/// [Outgoing], the same path as texts) and applying the contact's receipts.
class ReadReceipts {
  ReadReceipts({
    required this.repo,
    required this.outgoing,
    required this.flush,
    this.enabled = true,
    this.onChanged,
    bool Function()? stopped,
    DateTime Function()? clock,
  })  : _now = clock ?? DateTime.now,
        _stopped = stopped ?? (() => false);

  final ChatRepository repo;
  final Outgoing outgoing;

  /// Starts sending queued receipts in the background.
  final void Function() flush;
  final Future<void> Function(bool enabled)? onChanged;
  final DateTime Function() _now;
  final bool Function() _stopped;

  /// Whether receipts are sent and applied (an account setting).
  bool enabled;

  static const batchSize = 200;

  final _marking = <String, WorkLoop<void>>{};

  Future<void> setEnabled(bool value) async {
    if (enabled == value) return;
    enabled = value;
    await onChanged?.call(value);
    repo.publish(ChatChanges()..settings = true);
  }

  /// Marks all unread incoming messages from [peer] as read locally and, when
  /// read receipts are enabled, sends a silent E2EE read receipt.
  ///
  /// One run per peer at a time: a call during a run (new messages arrived
  /// while the receipt was being encrypted) makes the run repeat once.
  /// Completes when nothing is left to mark.
  Future<void> markRead(String peer) => _marking
      .putIfAbsent(
          peer,
          () => WorkLoop<void>(() => _markRead(peer),
              initial: null, combine: (_, _) {}, stopped: _stopped))
      .run();

  Future<void> _markRead(String peer) async {
    final conversation = Conversation.directId(peer);
    final all = await repo.unreadIncomingIds(conversation);
    if (all.isEmpty) return;
    final now = _now();
    // Undecryptable messages are read locally only: a receipt cannot name
    // them (their id is the envelope's).
    final ids =
        await repo.unreadIncomingIds(conversation, receiptable: true);
    if (ids.length < all.length) {
      final local = {...all}..removeAll(ids);
      await repo.markIncomingRead(conversation, local.toList(), now);
    }
    if (ids.isEmpty) return;
    final initial = await repo.contact(peer);
    final blocked = await repo.isBlocked(repo.db, peer);
    if (!enabled ||
        blocked ||
        initial == null ||
        initial.needsConfirmation ||
        initial.deviceId == null) {
      await repo.markIncomingRead(conversation, ids, now);
      return;
    }
    var current = initial;
    var queued = false;
    for (var i = 0; i < ids.length; i += batchSize) {
      final batch = ids.sublist(i, (i + batchSize).clamp(0, ids.length));
      final QueueResult r;
      try {
        r = await outgoing.queue(
          current,
          payload: PayloadCodec.read(batch, now),
          messageId: '',
          silent: true,
          persist: (w) => repo.markIncomingReadIn(w, conversation, batch, now),
        );
      } on Object {
        // Offline or claim/encrypt failed: still mark read locally, skip receipt.
        await repo.markIncomingRead(conversation, ids.sublist(i), now);
        break;
      }
      if (!r.queued) {
        // Key changed or no PQ prekeys: mark the rest read locally only.
        await repo.markIncomingRead(conversation, ids.sublist(i), now);
        break;
      }
      queued = true;
      current = r.contact!;
    }
    if (queued) flush();
  }

  /// Applies the contact's receipt (inside the transaction that stored the
  /// decrypted envelope). Ignored while receipts are off.
  Future<void> apply(ChatWriter w, String sender, ReadPayload p,
      DateTime acceptedAt) async {
    if (!enabled || p.ids.isEmpty) return;
    await repo.markOutgoingRead(w, Conversation.directId(sender), p.ids,
        MessageService.sentAt(p.ts, acceptedAt));
  }
}
