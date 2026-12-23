import '../../api/api_client.dart';
import '../chat_repository.dart';
import '../transport/api_guard.dart';

/// An invite as shown in a QR code or shared as text: `msgr:<token>`.
abstract final class InviteCode {
  static const _prefix = 'msgr:';

  static String encode(String token) => '$_prefix$token';

  /// Accepts the QR content, a shared message that contains it, or a bare token.
  static String? parse(String text) {
    final m = RegExp(r'msgr:([A-Za-z0-9_-]{16,})').firstMatch(text);
    if (m != null) return m.group(1);
    final t = text.trim();
    return RegExp(r'^[A-Za-z0-9_-]{16,}$').hasMatch(t) ? t : null;
  }
}

class Invite {
  const Invite(this.token, this.expiresAt);
  final String token;
  final DateTime expiresAt;
  String get code => InviteCode.encode(token);
}

/// Contacts and the trust in their keys: syncing with the server, invites,
/// confirming a changed key. Each contact has a direct conversation
/// ([ChatRepository.upsertContact] creates it).
class ContactService {
  ContactService(
      {required this.api,
      required this.repo,
      required this.guard,
      this.onTrustRestored});

  final ApiClient api;
  final ChatRepository repo;
  final ApiGuard guard;

  /// The server reports the trusted key again for a contact whose new key
  /// the user rejected: nothing is pending any more. Must not wait for
  /// sending (it may be called while a send is in progress).
  final void Function(String userId)? onTrustRestored;

  Future<void> _upsert(Map<String, dynamic> j) async {
    if (await repo.upsertContact(j)) {
      onTrustRestored?.call(j['user_id'] as String);
    }
  }

  Future<Contact?> get(String userId) => repo.contact(userId);

  Future<void> sync() => guard(() async {
        final j = await api.authGet('/v1/contacts');
        for (final c in (j['contacts'] as List).cast<Map<String, dynamic>>()) {
          await _upsert(c);
        }
      });

  /// Reloads [userId] from the server; null if they are no longer a contact.
  Future<Contact?> refresh(String userId) => guard(() async {
        try {
          await _upsert(await api.authGet('/v1/contacts/$userId'));
        } on ApiException catch (e) {
          if (e.code != 'not_a_contact') rethrow;
          return null;
        }
        return repo.contact(userId);
      });

  Future<Invite> createInvite() => guard(() async {
        final j = await api.authPost('/v1/invites');
        return Invite(j['token'] as String,
            DateTime.parse(j['expires_at'] as String));
      });

  /// Redeems an invite: both users become contacts.
  Future<Contact> redeemInvite(String token) => guard(() async {
        final j = await api.authPost('/v1/invites/redeem', {'token': token});
        await _upsert(j);
        return (await repo.contact(j['user_id'] as String))!;
      });

  /// The user accepted the contact's current key or conflicting device, as
  /// shown to them ([seen]). Returns false when it changed meanwhile (then
  /// nothing is confirmed).
  Future<bool> confirmKey(String userId,
          {required Contact seen, bool verify = false}) =>
      repo.confirmKey(userId, seen: seen, verify: verify);

  /// The user does not trust the pending key or device ([seen] as shown to
  /// them); see [ChatRepository.rejectKey].
  Future<bool> rejectKey(String userId, {required Contact seen}) =>
      repo.rejectKey(userId, seen: seen);
}
