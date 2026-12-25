/// What changed in the chat data in one committed write (or in several,
/// merged). Screens listen only to the part they show:
/// - the chat list: [list] (chats added or removed) and [conversations]
///   (a chat's contact, last message or unread count);
/// - a chat: its id in [conversations] and its messages in [messages];
/// - settings: [settings].
class ChatChanges {
  ChatChanges();

  /// Conversations whose row, contact or latest message changed.
  final Set<String> conversations = {};

  /// Conversation id → ids of messages inserted or updated in it.
  final Map<String, Set<String>> messages = {};

  /// The set of conversations changed (one was added or removed).
  bool list = false;

  /// An account setting changed (read receipts on/off).
  bool settings = false;

  /// Incoming group invites changed.
  bool invites = false;

  /// The blocked-users list changed.
  bool blocks = false;

  bool get isEmpty =>
      conversations.isEmpty &&
      messages.isEmpty &&
      !list &&
      !settings &&
      !invites &&
      !blocks;

  void conversation(String id) => conversations.add(id);

  void message(String conversationId, String messageId) =>
      messages.putIfAbsent(conversationId, () => {}).add(messageId);

  void addAll(ChatChanges other) {
    conversations.addAll(other.conversations);
    for (final e in other.messages.entries) {
      messages.putIfAbsent(e.key, () => {}).addAll(e.value);
    }
    list |= other.list;
    settings |= other.settings;
    invites |= other.invites;
    blocks |= other.blocks;
  }

  static ChatChanges merge(Iterable<ChatChanges> all) {
    final out = ChatChanges();
    for (final c in all) {
      out.addAll(c);
    }
    return out;
  }

  @override
  String toString() => 'ChatChanges(conversations: $conversations, '
      'messages: $messages, list: $list, settings: $settings, '
      'invites: $invites, blocks: $blocks)';
}
