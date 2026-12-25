import 'dart:convert';

import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:uuid/uuid.dart';

import '../../api/api_client.dart';
import '../chat_repository.dart';
import '../transport/api_guard.dart';

/// Abuse report reasons defined by the server contract (`ReportReason`).
enum ReportReason {
  spam('spam'),
  harassment('harassment'),
  violence('violence'),
  sexualContent('sexual_content'),
  childSafety('child_safety'),
  otherIllegal('other_illegal'),
  other('other');

  const ReportReason(this.apiValue);
  final String apiValue;
}

/// Server-enforced Unicode code-point (rune) limits for abuse reports.
const int maxReportCommentChars = 2000;
const int maxReportMessageChars = 4000;
const int maxReportMessages = 10;

/// Whether [id] is a valid non-nil UUID acceptable as `ReportMessage.message_id`.
bool isValidReportMessageId(String id) =>
    id != '00000000-0000-0000-0000-000000000000' &&
    Uuid.isValidUUID(fromString: id);

/// Truncates [input] to at most [maxRunes] Unicode code points without
/// splitting a surrogate pair or grapheme cluster (e.g. multi-codepoint emoji).
/// Replaces NUL (`U+0000`) with `U+FFFD`.
({String text, bool truncated}) truncateUnicode(String input, int maxRunes) {
  final clean = input.replaceAll('\x00', '\uFFFD');
  if (clean.runes.length <= maxRunes) {
    return (text: clean, truncated: false);
  }
  final buf = StringBuffer();
  var count = 0;
  for (final cluster in clean.characters) {
    final len = cluster.runes.length;
    if (count + len > maxRunes) break;
    buf.write(cluster);
    count += len;
  }
  final out = buf.isEmpty
      ? String.fromCharCodes(clean.runes.take(maxRunes))
      : buf.toString();
  return (text: out, truncated: true);
}

/// One message prepared for a report preview and request body.
class ReportMessageItem {
  const ReportMessageItem({
    required this.messageId,
    required this.senderUserId,
    required this.senderName,
    required this.sentAt,
    required this.text,
    required this.truncated,
  });

  factory ReportMessageItem.fromChatMessage(
    ChatMessage message, {
    required String senderUserId,
    required String senderName,
  }) {
    final t = truncateUnicode(message.body, maxReportMessageChars);
    return ReportMessageItem(
      messageId: message.id,
      senderUserId: senderUserId,
      senderName: senderName,
      sentAt: message.sentAt,
      text: t.text,
      truncated: t.truncated,
    );
  }

  final String messageId;
  final String senderUserId;
  final String senderName;
  final DateTime sentAt;
  final String text;
  final bool truncated;

  Map<String, Object?> toApiJson() => {
        'message_id': messageId,
        'sender_user_id': senderUserId,
        'sent_at': sentAt.toUtc().toIso8601String(),
        'text': text,
      };
}

/// Immutable report payload used for both the confirmation preview and the
/// `POST /v1/reports` request, ensuring the preview matches the exact request
/// body and retries reuse the same `client_report_id` until content changes.
class ReportSubmission {
  ReportSubmission._({
    required this.clientReportId,
    required this.contentKey,
    required this.targetUserId,
    required this.targetGroupId,
    required this.reason,
    required this.comment,
    required this.messages,
    required this.body,
  });

  static const _uuid = Uuid();

  /// Builds a submission from the user's selections. If [previous] has the
  /// exact same canonical content, reuses [previous] (keeping the same
  /// `client_report_id` and exact JSON body for idempotent retry).
  factory ReportSubmission.create({
    String? targetUserId,
    String? targetGroupId,
    required ReportReason reason,
    String comment = '',
    List<ReportMessageItem> messages = const [],
    ReportSubmission? previous,
    String Function()? idGenerator,
  }) {
    final trimmedComment =
        truncateUnicode(comment.trim(), maxReportCommentChars).text;
    final capped = messages.length > maxReportMessages
        ? messages.sublist(0, maxReportMessages)
        : List<ReportMessageItem>.unmodifiable(messages);
    final apiMessages = [for (final m in capped) m.toApiJson()];

    final contentMap = <String, Object?>{
      'target_user_id': ?targetUserId,
      'target_group_id': ?targetGroupId,
      'reason': reason.apiValue,
      if (trimmedComment.isNotEmpty) 'comment': trimmedComment,
      if (apiMessages.isNotEmpty) 'messages': apiMessages,
    };
    final contentKey = jsonEncode(contentMap);
    if (previous != null && previous.contentKey == contentKey) {
      return previous;
    }

    final clientReportId = (idGenerator ?? _uuid.v4)();
    final body = <String, Object?>{
      'client_report_id': clientReportId,
      ...contentMap,
    };
    return ReportSubmission._(
      clientReportId: clientReportId,
      contentKey: contentKey,
      targetUserId: targetUserId,
      targetGroupId: targetGroupId,
      reason: reason,
      comment: trimmedComment,
      messages: capped,
      body: Map<String, Object?>.unmodifiable(body),
    );
  }

  final String clientReportId;
  final String contentKey;
  final String? targetUserId;
  final String? targetGroupId;
  final ReportReason reason;
  final String comment;
  final List<ReportMessageItem> messages;
  final Map<String, Object?> body;
}

class ReportResult {
  const ReportResult({
    required this.reportId,
    required this.status,
    required this.createdAt,
  });

  factory ReportResult.fromJson(Map<String, dynamic> j) => ReportResult(
        reportId: j['report_id'] as int,
        status: j['status'] as String,
        createdAt: DateTime.parse(j['created_at'] as String).toLocal(),
      );

  final int reportId;
  final String status;
  final DateTime createdAt;
}

/// Submits abuse reports to `POST /v1/reports`. Never logs or persists report
/// contents locally.
class ReportService {
  ReportService({
    required this.api,
    required this.guard,
  });

  final ApiClient api;
  final ApiGuard guard;

  Future<ReportResult> submit(ReportSubmission submission) => guard(() async {
        final j = await api.authPost('/v1/reports', submission.body);
        return ReportResult.fromJson(j);
      });
}
