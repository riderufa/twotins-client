import '../../api/api_client.dart';
import '../chat_repository.dart';
import '../transport/api_guard.dart';

/// Manages the user's silent block list (`/v1/blocks`).
///
/// Server-first mutations: `block` and `unblock` hit the API first and update
/// the local database only after the server responds. A monotonic epoch guards
/// `sync()` so an in-flight `GET /v1/blocks` started before a local block or
/// unblock never overwrites the newer state.
class BlockService {
  BlockService({
    required this.api,
    required this.repo,
    required this.guard,
    this.onUnblocked,
  });

  final ApiClient api;
  final ChatRepository repo;
  final ApiGuard guard;

  /// Called after [unblock] commits locally (e.g. to re-fetch group invites
  /// that the server previously hid without sending a push/WS signal).
  final Future<void> Function(String userId)? onUnblocked;

  int _mutationEpoch = 0;

  /// Records a local mutation to `blocked_users` made outside [block]/[unblock]
  /// (e.g. removing a deleted account on `account_deleted`) so any in-flight
  /// `GET /v1/blocks` started before it will not re-insert the stale entry.
  void noteLocalMutation() => _mutationEpoch++;

  /// Fetches `GET /v1/blocks` and replaces the local block list unless a local
  /// block/unblock committed while the request was in flight.
  Future<void> sync() => guard(() async {
        for (var attempt = 0; attempt < 3; attempt++) {
          final startEpoch = _mutationEpoch;
          final j = await api.authGet('/v1/blocks');
          if (_mutationEpoch != startEpoch) {
            // A block/unblock happened while this GET was in flight: discard
            // the potentially stale snapshot. If this DB has never completed
            // an initial sync yet, retry so inbox processing is not stalled.
            if (await repo.hasBlocksSynced()) return;
            continue;
          }
          final raw =
              (j['blocks'] as List? ?? const []).cast<Map<String, dynamic>>();
          final list = [for (final item in raw) BlockedUser.fromJson(item)];
          if (_mutationEpoch != startEpoch) {
            if (await repo.hasBlocksSynced()) return;
            continue;
          }
          await repo.replaceBlockedUsers(list);
          return;
        }
      });

  /// Ensures the block list has been fetched at least once for this database
  /// before incoming envelopes are processed. Returns `true` when safe to
  /// process inbox (already synced, or sync just succeeded); returns `false`
  /// when this is a fresh database and the initial fetch failed transiently.
  Future<bool> ensureSynced() async {
    if (await repo.hasBlocksSynced()) return true;
    try {
      await sync();
      return await repo.hasBlocksSynced();
    } on NetworkException {
      return false;
    } on ApiException catch (e) {
      if (e.isSessionTerminal || e.isUpdateRequired) rethrow;
      return false;
    }
  }

  /// Silently blocks [userId] on the server first, then stores it locally.
  Future<BlockedUser> block(String userId) => guard(() async {
        final j = await api.authPut('/v1/blocks/$userId', const {});
        final blocked = BlockedUser.fromJson(j);
        _mutationEpoch++;
        await repo.upsertBlockedUser(blocked);
        return blocked;
      });

  /// Unblocks [userId] on the server first, then removes it locally and
  /// triggers [onUnblocked] (best-effort) so hidden group invites reappear.
  Future<void> unblock(String userId) => guard(() async {
        await api.authDelete('/v1/blocks/$userId');
        _mutationEpoch++;
        await repo.removeBlockedUser(userId);
        if (onUnblocked != null) {
          try {
            await onUnblocked!(userId);
          } on ApiException catch (e) {
            if (e.isSessionTerminal || e.isUpdateRequired) rethrow;
          } on Object {
            // Best-effort follow-up sync; unblock itself already succeeded.
          }
        }
      });
}
