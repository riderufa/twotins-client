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
    required this.deviceKeys,
    required this.settings,
    required this.shutdownMessenger,
    required this.clearNotifications,
    Future<Directory> Function()? supportDirectory,
    Future<Directory> Function()? cacheDirectory,
    this.clearInMemorySession,
    this.onStep,
  })  : _supportDirectory = supportDirectory ?? getApplicationSupportDirectory,
        _cacheDirectory = cacheDirectory ?? getTemporaryDirectory;

  final KeyValueStore kv;
  final AuthStore authStore;
  final DeviceKeyStore deviceKeys;
  final SettingsStore settings;
  final Future<void> Function() shutdownMessenger;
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
  /// (`shutdownMessenger`, `e2ee.keys.pending`, `clearNotifications`) are left
  /// untouched so account B is unaffected.
  ///
  /// When [expectedMarkerId] is provided, `auth.pending_deletion` is cleared
  /// only if the stored marker still has that id.
  Future<bool> wipe(
    String userId, {
    bool isCurrentAccount = true,
    String? expectedMarkerId,
  }) async {
    var hadError = false;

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
    // deleting any database files (only when wiping the active account).
    await runCritical('shutdownMessenger', () async {
      if (isCurrentAccount) await shutdownMessenger();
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

    // 7-8. Delete active E2EE keys and device credentials ONLY if they belong
    // to this account. Active keys are deleted before auth.device so a crash
    // in between still sees device.userId == userId on retry.
    DeviceCredentials? device;
    var deviceLoaded = false;
    try {
      device = await authStore.loadDevice();
      deviceLoaded = true;
    } on Object catch (e, st) {
      hadError = true;
      if (kDebugMode) debugPrint('AccountWiper.loadDevice failed: $e\n$st');
    }

    final ownsDevice = deviceLoaded && device != null && device.userId == userId;

    await runCritical('deleteActiveDeviceKeys', () async {
      if (ownsDevice) await deviceKeys.discardActive();
    });

    await runCritical('deleteDeviceCredentials', () async {
      if (ownsDevice) await authStore.saveDevice(null);
    });

    // 9. Discard unactivated pending E2EE keys only when wiping the active
    // account (another account signed in on this phone may own pending keys).
    await runCritical('deletePendingDeviceKeys', () async {
      if (isCurrentAccount) await deviceKeys.discardPending();
    });

    // 10. Clear persisted and in-memory session ONLY if it belongs to userId.
    await runCritical('deleteSession', () async {
      final session = await authStore.loadSession();
      if (session != null && session.userId == userId) {
        await authStore.saveSession(null);
      }
      clearInMemorySession?.call(userId);
    });

    // 11. Best-effort clear delivered OS notifications (only for the active
    // account so another signed-in account keeps its notifications).
    await onStep?.call('clearNotifications');
    if (isCurrentAccount) {
      try {
        await clearNotifications();
      } on Object catch (e) {
        if (kDebugMode) debugPrint('AccountWiper.clearNotifications failed: $e');
      }
    }

    // 12. Clear the pending-deletion marker LAST, only when all critical steps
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
