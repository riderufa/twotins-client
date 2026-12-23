import 'package:messenger/chat/chat_repository.dart';

/// Stores a message with [peer] through the repository, as the app would
/// (direct conversation created, denormalized fields kept up to date).
Future<ChatMessage> addMessage(
  ChatRepository repo, {
  required String peer,
  required String id,
  bool outgoing = false,
  String? body,
  DateTime? sentAt,
  MessageStatus? status,
  DateTime? readAt,
}) async {
  final m = ChatMessage(
    id: id,
    conversationId: Conversation.directId(peer),
    senderUserId: outgoing ? null : peer,
    outgoing: outgoing,
    body: body ?? id,
    sentAt: sentAt ?? DateTime.now(),
    status: status ?? (outgoing ? MessageStatus.sent : MessageStatus.received),
    readAt: readAt,
  );
  await repo.write((w) async {
    await repo.ensureDirect(w, peer);
    if (outgoing) {
      await repo.saveOutgoing(w, m);
    } else {
      await repo.insertIncoming(w, m);
    }
  });
  return (await repo.message(id))!;
}
