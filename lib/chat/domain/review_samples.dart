import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite_sqlcipher/sqlite_api.dart' show Transaction;
import 'package:uuid/uuid.dart';

import '../../api/api_client.dart';
import '../chat_repository.dart';
import '../transport/api_guard.dart';

/// Seeds local-only sample messages and the group title for app store review
/// accounts once per local database.
///
/// Nothing created here ever enters the outbox, is encrypted, or triggers read
/// receipts or notifications. Ordinary accounts without an unnamed active
/// group never call `GET /v1/me` for this check.
class ReviewSamplesService {
  ReviewSamplesService({
    required this.api,
    required this.repo,
    required this.guard,
    DateTime Function()? clock,
    String Function()? idGenerator,
    @visibleForTesting this.onBeforeCommit,
  })  : _now = clock ?? DateTime.now,
        _newId = idGenerator ?? _uuid.v4;

  static const _uuid = Uuid();

  /// Local title given to the review group when it has none yet.
  static const groupName = 'Test group';

  static const _directSamples = <(bool outgoing, String body, int minutesAgo)>[
    (false, 'This is a sample message. Test Contact does not reply.', 12),
    (true, 'Got it, thanks! Trying out a direct chat.', 10),
    (
      false,
      'You can send messages, attach photos, block, or report from here.',
      8,
    ),
    (true, 'Looks good.', 6),
  ];

  static const _groupSamples = <(bool outgoing, String body, int minutesAgo)>[
    (
      false,
      'This is a sample group message. Test Contact does not reply.',
      9,
    ),
    (true, 'Hello! Testing the group chat here.', 7),
    (false, 'Messages in this group are end-to-end encrypted.', 5),
    (true, 'Everything is clear.', 3),
  ];

  final ApiClient api;
  final ChatRepository repo;
  final ApiGuard guard;
  final DateTime Function() _now;
  final String Function() _newId;

  @visibleForTesting
  Future<void> Function(Transaction t)? onBeforeCommit;

  Future<bool>? _inFlight;

  /// Checks whether this account is a review account that has not yet been
  /// seeded on this device, and if so seeds the group title and sample
  /// messages in a single database transaction.
  ///
  /// Concurrent calls coalesce into one in-flight run.
  Future<bool> seedIfNeeded() {
    final active = _inFlight;
    if (active != null) return active;
    Future<bool> run() async {
      try {
        return await _seedIfNeeded();
      } finally {
        _inFlight = null;
      }
    }

    return _inFlight = run();
  }

  Future<bool> _seedIfNeeded() async {
    if (await repo.hasReviewSamplesSeeded()) return false;
    if (!await repo.hasUnnamedActiveGroup()) return false;

    final me = await guard(() => api.authGet('/v1/me'));
    final review = me['review'];
    if (review is! Map) return false;
    final contactUserId = review['contact_user_id'];
    final groupId = review['group_id'];
    if (contactUserId is! String ||
        contactUserId.isEmpty ||
        groupId is! String ||
        groupId.isEmpty) {
      return false;
    }

    final now = _now();
    final directConvId = Conversation.directId(contactUserId);
    final groupConvId = Conversation.groupConversationId(groupId);

    ChatMessage buildSample(
      String conversationId,
      bool outgoing,
      String body,
      int minutesAgo,
    ) {
      final sentAt = now.subtract(Duration(minutes: minutesAgo));
      return ChatMessage(
        id: _newId(),
        conversationId: conversationId,
        senderUserId: outgoing ? null : contactUserId,
        outgoing: outgoing,
        body: body,
        sentAt: sentAt,
        status: outgoing ? MessageStatus.sent : MessageStatus.received,
        readAt: outgoing ? null : sentAt,
      );
    }

    final directMessages = [
      for (final (outgoing, body, minutesAgo) in _directSamples)
        buildSample(directConvId, outgoing, body, minutesAgo),
    ];
    final groupMessages = [
      for (final (outgoing, body, minutesAgo) in _groupSamples)
        buildSample(groupConvId, outgoing, body, minutesAgo),
    ];

    return repo.seedReviewSamples(
      contactUserId: contactUserId,
      groupId: groupId,
      groupName: groupName,
      directMessages: directMessages,
      groupMessages: groupMessages,
      onBeforeCommit: onBeforeCommit,
    );
  }
}
