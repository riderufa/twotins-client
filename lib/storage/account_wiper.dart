import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode, kIsWeb;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../crypto/device_keys.dart';
import 'secure_store.dart';

/// Wipes all local data belonging to a single deleted account without touching
/// data of any other account on the same phone.
///
/// Every step is idempotent and isolated: a failure in one step does not cancel
/// the remaining steps, and the `auth.pending_deletion` marker is cleared last
/// (only when all critical steps succeeded) so that a crash or I/O error
/// mid-wipe is resumed on the next launch.
class AccountWiper {
  AccountWiper({
    required this.kv,
    required this.authStore,
    required this.settings,
    required this.shutdownMessenger,
    required this.clearNotifications,
    DeviceKeyStore Function(String userId)? deviceKeysFor,
    this.waitForMessengerClose,
    Future<Directory> Function()? supportDirectory,
    Future<Directory> Function()? cacheDirectory,
    this.clearInMemorySession,
    this.onStep,
  })  : _deviceKeysFor = deviceKeysFor ?? ((userId) => DeviceKeyStore(kv, userId)),
        _supportDirectory = supportDirectory ?? getApplicationSupportDirectory,
        _cacheDirectory = cacheDirectory ?? getTemporaryDirectory;

  final KeyValueStore kv;
  final AuthStore authStore;
  final DeviceKeyStore Function(String userId) _deviceKeysFor;
  final SettingsStore settings;
  final Future<void> Function() shutdownMessenger;
  final Future<void> Function(String userId)? waitForMessengerClose;
  final Future<void> Function() clearNotifications;
  final Future<Directory> Function() _supportDirectory;
  final Future<Directory> Function() _cacheDirectory;

  /// Clears in-memory tokens in `ApiClient` when they belong to the wiped user.
  final void Function(String userId)? clearInMemorySession;

  /// Optional test hook called before each step executes (throwing here
  /// simulates a process kill at that step).
  final Future<void> Function(String step)? onStep;

  static const dbSidecarSuffixes = ['', '-wal', '-shm', '-journal'];

  /// Ordered step names for deterministic crash-recovery tests.
  static const steps = [
    'shutdownMessenger',
    'deleteDatabase',
    'deleteDatabaseKey',
    'deleteAttachments',
    'deletePreviewCache',
    'deleteSettings',
    'deleteActiveDeviceKeys',
    'deleteDeviceCredentials',
    'deletePendingDeviceKeys',
    'deletePasskeyHandles',
    'deleteSession',
    'clearNotifications',
    'clearPendingDeletion',
  ];

  /// Deletes all local data for [userId]. Returns `true` if every critical
  /// step succeeded (and `auth.pending_deletion` was cleared), or `false` if
  /// any critical step failed (in which case the marker is kept for retry).
  ///
  /// When [isCurrentAccount] is `false` (finishing a leftover wipe of account A
  /// while account B is signed in), shared active-session resources
  /// (`shutdownMessenger`, `clearNotifications`) are left untouched so account
  /// B is unaffected, while all per-account records of [userId] (including
  /// active/pending E2EE keys, device credentials, and passkey handles) are
  /// still wiped.
  ///
  /// When [expectedMarkerId] is provided, `auth.pending_deletion` is cleared
  /// only if the stored marker still has that id.
  Future<bool> wipe(
    String userId, {
    bool isCurrentAccount = true,
    String? expectedMarkerId,
  }) async {
    var hadError = false;
    final keys = _deviceKeysFor(userId);

    Future<void> runCritical(String name, Future<void> Function() action) async {
      await onStep?.call(name);
      try {
        await action();
      } on Object catch (e, st) {
        hadError = true;
        if (kDebugMode) debugPrint('AccountWiper.$name failed: $e\n$st');
      }
    }

    // 1. Stop messenger and wait for the account database to close before
    // deleting any database files. Always also wait on any already-closing
    // messenger of [userId] (e.g. if messengerProvider was just disposed before
    // wipe() started).
    await runCritical('shutdownMessenger', () async {
      if (isCurrentAccount) {
        await shutdownMessenger();
      }
      await waitForMessengerClose?.call(userId);
    });

    // 2. Delete messenger_<userId>.db and SQLite sidecar files.
    await runCritical('deleteDatabase', () async {
      if (kIsWeb) return;
      final dir = await _supportDirectory();
      for (final suffix in dbSidecarSuffixes) {
        final file = File(p.join(dir.path, 'messenger_$userId.db$suffix'));
        await _deleteFileIfExists(file);
      }
    });

    // 3. Delete the SQLCipher key for this account.
    await runCritical(
        'deleteDatabaseKey', () => kv.write('db.key.$userId', null));

    // 4. Delete encrypted attachments of this account.
    await runCritical('deleteAttachments', () async {
      if (kIsWeb) return;
      final dir = await _supportDirectory();
      await _deleteDirIfExists(Directory(p.join(dir.path, 'attachments', userId)));
    });

    // 5. Delete temporary decrypted preview cache of this account.
    await runCritical('deletePreviewCache', () async {
      if (kIsWeb) return;
      final cache = await _cacheDirectory();
      await _deleteDirIfExists(
          Directory(p.join(cache.path, 'attachment_preview', userId)));
    });

    // 6. Delete per-account preferences.
    await runCritical(
        'deleteSettings', () => settings.clearAccountSettings(userId));

    // 7-10. Delete per-account active E2EE keys, device credentials, pending
    // E2EE keys, and passkey userHandle mappings for [userId]. Each lives
    // under [userId]'s own key (or filtered entry), so wiping them never
    // touches another account even when another account is currently signed in.
    await runCritical('deleteActiveDeviceKeys', keys.discardActive);

    await runCritical(
        'deleteDeviceCredentials', () => authStore.clearDevice(userId));

    await runCritical('deletePendingDeviceKeys', keys.discardPending);

    await runCritical(
        'deletePasskeyHandles', () => authStore.clearPasskeyHandles(userId));

    // 11. Clear persisted and in-memory session ONLY if it belongs to userId.
    await runCritical('deleteSession', () async {
      final session = await authStore.loadSession();
      if (session != null && session.userId == userId) {
        await authStore.saveSession(null);
      }
      clearInMemorySession?.call(userId);
    });

    // 12. Best-effort clear delivered OS notifications (only for the active
    // account so another signed-in account keeps its notifications).
    await onStep?.call('clearNotifications');
    if (isCurrentAccount) {
      try {
        await clearNotifications();
      } on Object catch (e) {
        if (kDebugMode) debugPrint('AccountWiper.clearNotifications failed: $e');
      }
    }

    // 13. Clear the pending-deletion marker LAST, only when all critical steps
    // succeeded and the marker still matches expectedMarkerId (if supplied).
    if (!hadError) {
      await runCritical('clearPendingDeletion', () async {
        if (expectedMarkerId != null && expectedMarkerId.isNotEmpty) {
          final current = await authStore.loadPendingDeletion();
          if (current == null || current.id != expectedMarkerId) return;
        }
        await authStore.savePendingDeletion(null);
      });
    }

    return !hadError;
  }

  static Future<void> _deleteFileIfExists(File file) async {
    try {
      await file.delete();
    } on PathNotFoundException {
      // Already absent.
    }
  }

  static Future<void> _deleteDirIfExists(Directory dir) async {
    try {
      await dir.delete(recursive: true);
    } on PathNotFoundException {
      // Already absent.
    }
  }
}
