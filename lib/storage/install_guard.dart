import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'secure_store.dart';

/// Keychain / Keystore key for the paired installation identifier.
const installIdKey = 'install.id';

/// File-side storage for the paired installation identifier and local data
/// cleanup on a fresh install or backup restore.
abstract class InstallFiles {
  /// Returns the persisted install id, or `null` if the marker file is absent
  /// or empty. Throws on unexpected I/O errors so a transient read failure
  /// never triggers a wipe.
  Future<String?> readInstallId();

  /// Persists [installId] to the marker file.
  Future<void> writeInstallId(String installId);

  /// Deletes all app-owned local data (SQLCipher databases and SQLite sidecar
  /// files, the attachments directory, and the marker file) if present.
  Future<void> deleteLocalData();
}

/// Ensures the keychain and local app storage belong to the same installation.
///
/// Pairing a random `install_id` in both secure storage ([installIdKey]) and a
/// file in `Application Support` catches both desynchronization cases:
/// - **iOS reinstall:** app files are removed by the OS while keychain entries
///   survive.
/// - **Backup restore to a new phone:** app files are restored while keychain
///   entries with `first_unlock_this_device` are not migrated.
///
/// Updating from a pre-release build that does not have the marker pair resets
/// local state once on first launch; no migration is performed before the first
/// release.
///
/// Order on mismatch (crash-safe at every step):
/// 1. Wipe all app entries in [store] (`deleteAll`).
/// 2. Delete local app data via [files] (`deleteLocalData`).
/// 3. Write the new id to [store] first.
/// 4. Write the new id to [files] last.
///
/// If a crash happens at any step before (4) completes, the next launch sees a
/// missing or mismatched pair and cleanly runs the sequence again.
///
/// Returns `true` if a reset was performed, or `false` if both markers already
/// existed and matched.
Future<bool> reconcileInstall({
  required KeyValueStore store,
  required InstallFiles files,
  String Function()? generateId,
}) async {
  final keychainId = _normalize(await store.read(installIdKey));
  final fileId = _normalize(await files.readInstallId());
  if (keychainId != null && fileId != null && keychainId == fileId) {
    return false;
  }

  await resetInstall(store: store, files: files, generateId: generateId);
  return true;
}

/// Wipes all app entries in [store] and local app data via [files], then writes
/// a fresh paired installation identifier (keychain first, file last).
///
/// Used both by [reconcileInstall] on marker mismatch and by user-confirmed
/// recovery from a permanently broken Android Keystore.
Future<void> resetInstall({
  required KeyValueStore store,
  required InstallFiles files,
  String Function()? generateId,
}) async {
  await store.deleteAll();
  await files.deleteLocalData();

  final newId = (generateId ?? _generateInstallId)();
  await store.write(installIdKey, newId);
  await files.writeInstallId(newId);
}

/// Runs [reconcileInstall] against the platform secure storage, the app
/// support directory, and the temporary preview cache directory.
Future<bool> reconcilePlatformInstall({
  KeyValueStore? store,
  Directory? directory,
  Directory? cacheDirectory,
}) async {
  final dir = directory ?? await getApplicationSupportDirectory();
  final cacheDir = cacheDirectory ?? await getTemporaryDirectory();
  return reconcileInstall(
    store: store ?? PlatformSecureStore(),
    files: DiskInstallFiles(dir, cacheDirectory: cacheDir),
  );
}

/// Runs [resetInstall] against the platform secure storage, the app support
/// directory, and the temporary preview cache directory.
Future<void> resetPlatformInstall({
  KeyValueStore? store,
  Directory? directory,
  Directory? cacheDirectory,
}) async {
  final dir = directory ?? await getApplicationSupportDirectory();
  final cacheDir = cacheDirectory ?? await getTemporaryDirectory();
  await resetInstall(
    store: store ?? PlatformSecureStore(),
    files: DiskInstallFiles(dir, cacheDirectory: cacheDir),
  );
}

String? _normalize(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  return trimmed;
}

String _generateInstallId() {
  final r = Random.secure();
  final bytes = List<int>.generate(16, (_) => r.nextInt(256));
  return base64UrlEncode(bytes).replaceAll('=', '');
}

/// On-disk implementation of [InstallFiles] backed by the app support directory
/// (and optionally the temporary cache directory for decrypted previews).
class DiskInstallFiles implements InstallFiles {
  DiskInstallFiles(this.directory, {this.cacheDirectory});

  final Directory directory;
  final Directory? cacheDirectory;

  static const markerFileName = 'install_id';
  static const _tempMarkerFileName = 'install_id.tmp';
  static const attachmentsDirName = 'attachments';
  static const previewCacheDirName = 'attachment_preview';

  File get _markerFile => File(p.join(directory.path, markerFileName));
  File get _tempMarkerFile => File(p.join(directory.path, _tempMarkerFileName));

  @override
  Future<String?> readInstallId() async {
    // Read directly and catch only PathNotFoundException: File.exists() masks
    // stat() errors like EACCES/EIO as false, which would falsely trigger a wipe.
    try {
      final text = (await _markerFile.readAsString()).trim();
      return text.isEmpty ? null : text;
    } on PathNotFoundException {
      return null;
    }
  }

  @override
  Future<void> writeInstallId(String installId) async {
    await directory.create(recursive: true);
    // Write to a temporary file and rename so a crash mid-write cannot leave
    // a truncated marker file.
    final tmp = _tempMarkerFile;
    await tmp.writeAsString(installId, flush: true);
    await tmp.rename(_markerFile.path);
  }

  @override
  Future<void> deleteLocalData() async {
    if (await directory.exists()) {
      final attachments = Directory(p.join(directory.path, attachmentsDirName));
      if (await attachments.exists()) {
        await attachments.delete(recursive: true);
      }

      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (name == markerFileName ||
            name == _tempMarkerFileName ||
            _isDatabaseFile(name)) {
          await entity.delete();
        }
      }
    }

    final cache = cacheDirectory;
    if (cache != null) {
      final previewDir = Directory(p.join(cache.path, previewCacheDirName));
      if (await previewDir.exists()) {
        await previewDir.delete(recursive: true);
      }
    }
  }

  static bool _isDatabaseFile(String name) =>
      name.startsWith('messenger_') &&
      (name.endsWith('.db') ||
          name.endsWith('.db-wal') ||
          name.endsWith('.db-shm') ||
          name.endsWith('.db-journal'));
}
