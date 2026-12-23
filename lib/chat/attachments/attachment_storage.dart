import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import 'filename_sanitizer.dart';

/// Manages on-disk storage for E2EE attachments:
/// - [ciphertextDir]: holds ONLY encrypted `.enc` (and `.enc.part`) files under
///   random UUID filenames; never uses original filenames; excluded from OS
///   cloud backups (iOS `NSURLIsExcludedFromBackupKey`, Android `allowBackup=false`).
///   The database stores ONLY relative filenames (`<uuid>.enc`), never absolute
///   paths, so iOS container UUID relocations across app updates never lose files.
/// - [previewCacheDir]: ephemeral decrypted files for viewing/export; cleared
///   at startup (and expired entries > 24 h removed).
class AttachmentStorage {
  AttachmentStorage._({
    required this.ciphertextDir,
    required this.previewCacheDir,
    required this.cacheRoot,
  });

  final Directory ciphertextDir;
  final Directory previewCacheDir;

  /// Root temporary/cache directory (`getTemporaryDirectory()`), used to safely
  /// identify temporary copies created by `image_picker` / `file_picker`.
  final Directory cacheRoot;

  /// Default minimum age before an unreferenced file in [ciphertextDir] is
  /// treated as an orphan (prevents racing with a freshly started transfer).
  static const Duration defaultOrphanMinAge = Duration(hours: 1);

  /// Maximum lifetime of exported/external-open preview files before cleanup.
  static const Duration previewMaxAge = Duration(hours: 24);

  static const _uuid = Uuid();
  static const _channel = MethodChannel('app.messenger/storage');

  /// Opens storage directories for [userId]. [baseDirectory] and
  /// [cacheDirectory] can be overridden in tests.
  static Future<AttachmentStorage> open({
    required String userId,
    String? baseDirectory,
    String? cacheDirectory,
  }) async {
    final base = baseDirectory ?? (await getApplicationSupportDirectory()).path;
    final cache = cacheDirectory ?? (await getTemporaryDirectory()).path;
    final ctDir = Directory(p.join(base, 'attachments', userId));
    final pvDir = Directory(p.join(cache, 'attachment_preview', userId));
    await ctDir.create(recursive: true);
    await pvDir.create(recursive: true);
    await _excludeFromBackup(ctDir.path);
    return AttachmentStorage._(
      ciphertextDir: ctDir,
      previewCacheDir: pvDir,
      cacheRoot: Directory(cache),
    );
  }

  /// Marks [dirPath] as excluded from iOS iCloud/iTunes backups. No-op on
  /// platforms without the native handler (Android uses manifest backup rules;
  /// tests run on Linux).
  static Future<void> _excludeFromBackup(String dirPath) async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('excludeFromBackup', {'path': dirPath});
    } on MissingPluginException {
      // Not registered in unit/headless tests.
    } on PlatformException {
      // Best effort.
    }
  }

  /// Allocates a new random **relative** ciphertext filename (`<uuid>.enc`)
  /// suitable for storing in `attachments.local_path`.
  String newCiphertextName() => '${_uuid.v4()}.enc';

  /// Resolves a stored `attachments.local_path` (relative filename, or legacy
  /// absolute path) into the current [ciphertextDir].
  String resolveCiphertextPath(String storedPath) =>
      p.join(ciphertextDir.path, p.basename(storedPath));

  /// Deterministic partial download path for [storedPath] (relative or absolute).
  String partPathFor(String storedPath) =>
      '${resolveCiphertextPath(storedPath)}.part';

  /// Allocates a temp preview path inside [previewCacheDir]. When
  /// [sanitizedFilename] is provided, places the file inside a fresh random
  /// subdirectory so external apps see the clean filename without collisions or
  /// path traversal.
  Future<String> newPreviewPath({
    String? sanitizedFilename,
    String kind = 'file',
  }) async {
    final sub = Directory(p.join(previewCacheDir.path, _uuid.v4()));
    await sub.create(recursive: true);
    final name = sanitizedFilename != null
        ? FilenameSanitizer.sanitize(sanitizedFilename, kind: kind)
        : FilenameSanitizer.defaultName(kind);
    return p.join(sub.path, name);
  }

  /// Deletes a single temporary preview file (and its random parent directory
  /// when inside [previewCacheDir]).
  Future<void> deletePreviewFile(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
      final parent = f.parent;
      if (p.isWithin(previewCacheDir.path, parent.path) &&
          await parent.exists()) {
        await parent.delete(recursive: true);
      }
    } on FileSystemException {
      // Best effort.
    }
  }

  /// Removes all temporary decrypted preview files (called on cold startup).
  Future<void> clearPreviewCache() async {
    try {
      if (await previewCacheDir.exists()) {
        await for (final entity in previewCacheDir.list()) {
          try {
            await entity.delete(recursive: true);
          } on FileSystemException {
            // Best effort.
          }
        }
      }
    } on FileSystemException {
      // Best effort.
    }
  }

  /// Removes preview entries older than [maxAge] (24 h by default).
  Future<void> clearExpiredPreviewCache({
    Duration maxAge = previewMaxAge,
    DateTime Function()? clock,
  }) async {
    final now = (clock ?? DateTime.now)();
    try {
      if (!await previewCacheDir.exists()) return;
      await for (final entity in previewCacheDir.list()) {
        try {
          final stat = await entity.stat();
          if (now.difference(stat.modified) > maxAge) {
            await entity.delete(recursive: true);
          }
        } on FileSystemException {
          // Best effort.
        }
      }
    } on FileSystemException {
      // Best effort.
    }
  }

  /// Deletes an encrypted attachment file and any associated `.part` file.
  Future<void> deleteCiphertext(String? storedPath) async {
    if (storedPath == null || storedPath.isEmpty) return;
    final resolved = resolveCiphertextPath(storedPath);
    for (final candidate in [resolved, '$resolved.part']) {
      try {
        final f = File(candidate);
        if (await f.exists()) await f.delete();
      } on FileSystemException {
        // Best effort.
      }
    }
  }

  /// Removes any file in [ciphertextDir] not referenced in [referencedPaths]
  /// and older than [minAge] (default 1 hour, preventing races with transfers
  /// starting concurrently). Matching is done by basename so container path
  /// relocations never misclassify valid files as orphans.
  Future<int> cleanOrphanFiles(
    Set<String> referencedPaths, {
    Duration minAge = defaultOrphanMinAge,
    DateTime Function()? clock,
  }) async {
    final now = (clock ?? DateTime.now)();
    final referencedNames = {
      for (final r in referencedPaths) p.basename(r),
    };
    var removed = 0;
    if (!await ciphertextDir.exists()) return 0;
    await for (final entity in ciphertextDir.list()) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      final base = name.endsWith('.part')
          ? name.substring(0, name.length - '.part'.length)
          : name;
      if (referencedNames.contains(name) || referencedNames.contains(base)) {
        continue;
      }
      try {
        if (minAge > Duration.zero) {
          final stat = await entity.stat();
          if (now.difference(stat.modified) < minAge) continue;
        }
        await entity.delete();
        removed++;
      } on FileSystemException {
        // Best effort.
      }
    }
    return removed;
  }

  /// Deletes a temporary copy created by `image_picker` / `file_picker` ONLY
  /// if [sourcePath] lies inside this app's cache directory ([cacheRoot], i.e.
  /// `getTemporaryDirectory()`), so user originals outside the app's cache are
  /// never deleted. Resolves symlinks (e.g. iOS `/var` vs `/private/var`).
  Future<void> deleteTempPickerCopyIfInCache(String sourcePath) async {
    try {
      final f = File(sourcePath);
      if (!await f.exists()) return;
      final canonical = await _canonicalPath(sourcePath);
      final resolvedCacheRoot = await _canonicalPath(cacheRoot.path);
      if (!p.isWithin(resolvedCacheRoot, canonical)) return;
      // Never delete inside our own ciphertextDir or previewCacheDir.
      final resolvedCt = await _canonicalPath(ciphertextDir.path);
      final resolvedPv = await _canonicalPath(previewCacheDir.path);
      if (p.isWithin(resolvedCt, canonical) ||
          p.isWithin(resolvedPv, canonical)) {
        return;
      }
      await f.delete();
    } on FileSystemException {
      // Best effort.
    }
  }

  static Future<String> _canonicalPath(String path) async {
    try {
      return await File(path).resolveSymbolicLinks();
    } on FileSystemException {
      try {
        return await Directory(path).resolveSymbolicLinks();
      } on FileSystemException {
        return p.normalize(path);
      }
    }
  }
}
