import 'dart:io';

import 'package:path/path.dart' as p;

/// Security policy for opening received attachments in external apps and for
/// detecting image formats whose metadata cannot be stripped locally.
abstract final class AttachmentOpenPolicy {
  /// Extensions that MUST NEVER be opened via "Open in..." (`open_filex`)
  /// because they can trigger app installation, code execution, or active
  /// web/script content. Users can only export/share them explicitly.
  static const Set<String> blockedOpenExtensions = {
    '.apk',
    '.apks',
    '.aab',
    '.xapk',
    '.exe',
    '.msi',
    '.bat',
    '.cmd',
    '.com',
    '.scr',
    '.pif',
    '.sh',
    '.bash',
    '.zsh',
    '.ps1',
    '.vbs',
    '.vbe',
    '.js',
    '.mjs',
    '.cjs',
    '.jse',
    '.hta',
    '.jar',
    '.dmg',
    '.pkg',
    '.app',
    '.deb',
    '.rpm',
    '.appimage',
    '.lnk',
    '.desktop',
    '.html',
    '.htm',
    '.xhtml',
    '.mhtml',
    '.svg',
    '.svgz',
  };

  /// Whitelisted extensions mapped to safe MIME types for `OpenFilex.open`.
  /// The sender's untrusted `att.mime` is NEVER passed to `OpenFilex.open`.
  static const Map<String, String> whitelistedOpenMimes = {
    // Images
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.png': 'image/png',
    '.webp': 'image/webp',
    '.gif': 'image/gif',
    '.bmp': 'image/bmp',
    '.heic': 'image/heic',
    '.heif': 'image/heif',
    // Video
    '.mp4': 'video/mp4',
    '.m4v': 'video/mp4',
    '.mov': 'video/quicktime',
    '.webm': 'video/webm',
    '.mkv': 'video/x-matroska',
    // Audio
    '.mp3': 'audio/mpeg',
    '.m4a': 'audio/mp4',
    '.ogg': 'audio/ogg',
    '.wav': 'audio/wav',
    '.flac': 'audio/flac',
    // Documents & text
    '.pdf': 'application/pdf',
    '.txt': 'text/plain',
    '.csv': 'text/csv',
    '.md': 'text/plain',
    '.json': 'application/json',
    '.rtf': 'application/rtf',
    '.doc': 'application/msword',
    '.docx':
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    '.xls': 'application/vnd.ms-excel',
    '.xlsx':
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    '.ppt': 'application/vnd.ms-powerpoint',
    '.pptx':
        'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    '.odt': 'application/vnd.oasis.opendocument.text',
    '.ods': 'application/vnd.oasis.opendocument.spreadsheet',
    '.odp': 'application/vnd.oasis.opendocument.presentation',
    // Archives
    '.zip': 'application/zip',
    '.tar': 'application/x-tar',
    '.gz': 'application/gzip',
    '.7z': 'application/x-7z-compressed',
  };

  /// Returns `true` if [sanitizedFilename] is allowed to be opened via
  /// "Open in..." (`open_filex`). Blocked types (APK, executables, HTML, SVG)
  /// return `false` and are restricted to explicit export/share only.
  static bool canOpenExternally(String sanitizedFilename) {
    final ext = p.extension(sanitizedFilename).toLowerCase();
    if (blockedOpenExtensions.contains(ext)) return false;
    return whitelistedOpenMimes.containsKey(ext);
  }

  /// Returns the safe MIME type derived strictly from [sanitizedFilename]'s
  /// extension, or `null` if external opening is blocked. Unknown non-blocked
  /// extensions return `application/octet-stream` (or `null` when callers check
  /// [canOpenExternally]).
  static String? safeOpenMime(String sanitizedFilename) {
    final ext = p.extension(sanitizedFilename).toLowerCase();
    if (blockedOpenExtensions.contains(ext)) return null;
    return whitelistedOpenMimes[ext] ?? 'application/octet-stream';
  }

  /// Extensions of image formats whose metadata (GPS/EXIF) is NOT stripped by
  /// the Rust JPEG/PNG/WebP stripper.
  static const Set<String> unstrippedImageExtensions = {
    '.heic',
    '.heif',
    '.hif',
    '.avif',
    '.tif',
    '.tiff',
    '.dng',
  };

  /// Returns `true` if the image at [filePath] (with [filename]) is in a
  /// format whose EXIF/GPS metadata cannot be stripped locally (HEIC, HEIF,
  /// AVIF, TIFF), so the UI should warn the user before sending.
  static Future<bool> isUnstrippedImageFormat(
    String filename, {
    String? filePath,
  }) async {
    final ext = p.extension(filename).toLowerCase();
    if (unstrippedImageExtensions.contains(ext)) return true;
    if (filePath == null) return false;
    try {
      final f = File(filePath);
      if (!await f.exists()) return false;
      final raf = await f.open();
      try {
        final header = await raf.read(16);
        return _hasUnstrippedImageMagic(header);
      } finally {
        await raf.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  static bool _hasUnstrippedImageMagic(List<int> h) {
    if (h.length >= 4) {
      // TIFF: "II*\0" or "MM\0*"
      if ((h[0] == 0x49 && h[1] == 0x49 && h[2] == 0x2A && h[3] == 0x00) ||
          (h[0] == 0x4D && h[1] == 0x4D && h[2] == 0x00 && h[3] == 0x2A)) {
        return true;
      }
    }
    if (h.length >= 12) {
      // ISO BMFF (HEIC/HEIF/AVIF): bytes 4..8 == "ftyp"
      if (h[4] == 0x66 && h[5] == 0x74 && h[6] == 0x79 && h[7] == 0x70) {
        final brand = String.fromCharCodes(h.sublist(8, 12));
        if (const {
          'heic',
          'heix',
          'hevc',
          'hevx',
          'heim',
          'heis',
          'mif1',
          'msf1',
          'avif',
          'avis',
        }.contains(brand)) {
          return true;
        }
      }
    }
    return false;
  }
}
