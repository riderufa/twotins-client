import 'dart:convert';

/// Sanitizes untrusted attachment filenames for display and export/open-with.
///
/// The original filename from an E2EE descriptor is untrusted input and must
/// NEVER be used directly as a filesystem path.
abstract final class FilenameSanitizer {
  /// Maximum filename length in UTF-8 bytes (safely below the 255-byte
  /// filesystem component limit on Linux, Android, macOS, and iOS).
  static const int maxUtf8Bytes = 200;
  static const int _maxExtUtf8Bytes = 16;

  static const _reservedNames = {
    'CON',
    'PRN',
    'AUX',
    'NUL',
    'COM1',
    'COM2',
    'COM3',
    'COM4',
    'COM5',
    'COM6',
    'COM7',
    'COM8',
    'COM9',
    'LPT1',
    'LPT2',
    'LPT3',
    'LPT4',
    'LPT5',
    'LPT6',
    'LPT7',
    'LPT8',
    'LPT9',
  };

  /// Matches ASCII control chars (0x00-0x1F, 0x7F-0x9F), Unicode bidi control
  /// characters (LRM/RLM/ALM, LRE/RLE/PDF/LRO/RLO, LRI/RLI/FSI/PDI), BOM, and
  /// line/paragraph separators.
  static final _unsafeChars = RegExp(
    r'[\x00-\x1F\x7F-\x9F\u061C\u200E\u200F\u2028\u2029\u202A-\u202E\u2066-\u2069\uFEFF]',
  );

  /// Sanitizes [raw] into a safe single-segment filename for display or export.
  ///
  /// - Removes control characters, NUL bytes, and bidi overrides (e.g. RLO).
  /// - Extracts only the final path segment (strips `/` and `\`).
  /// - Replaces filesystem-forbidden characters and neutralizes `..` sequences.
  /// - Truncates to [maxUtf8Bytes] UTF-8 bytes without splitting code points,
  ///   preserving a short extension if present.
  /// - Falls back to a safe default name when the result is empty.
  static String sanitize(String raw, {String kind = 'file'}) {
    // 1. Strip control characters and Unicode bidi overrides first so they
    //    cannot hide path separators or extensions.
    var s = raw.replaceAll(_unsafeChars, '');

    // 2. Take the final non-empty path segment across both `/` and `\`.
    final segments = s
        .split(RegExp(r'[/\\]+'))
        .map((seg) => seg.trim())
        .where((seg) => seg.isNotEmpty)
        .toList();
    s = segments.isEmpty ? '' : segments.last;

    // 3. Remove any remaining slashes or filesystem-forbidden characters and
    //    collapse `..` sequences.
    s = s.replaceAll(RegExp(r'[/\\:*?"<>|]'), '_');
    while (s.contains('..')) {
      s = s.replaceAll('..', '.');
    }

    // 4. Strip leading dots and whitespace, and trailing dots/spaces.
    s = s.replaceFirst(RegExp(r'^[\s.]+'), '');
    s = s.replaceFirst(RegExp(r'[\s.]+$'), '');

    if (s.isEmpty || s == '.' || s == '..') {
      return defaultName(kind);
    }

    // 5. Avoid Windows reserved device names (e.g. CON, NUL, CON.tar.gz).
    final firstDot = s.indexOf('.');
    final stem = firstDot > 0 ? s.substring(0, firstDot) : s;
    if (_reservedNames.contains(stem.toUpperCase())) {
      s = '_$s';
    }

    // 6. Truncate by UTF-8 byte length while preserving a short extension
    //    without splitting Unicode scalar values or reintroducing `..`.
    if (utf8.encode(s).length > maxUtf8Bytes) {
      final extIdx = s.lastIndexOf('.');
      if (extIdx > 0) {
        final ext = s.substring(extIdx);
        final extBytes = utf8.encode(ext).length;
        if (extBytes <= _maxExtUtf8Bytes && extBytes < maxUtf8Bytes) {
          final keepBytes = maxUtf8Bytes - extBytes;
          final prefix = _truncateUtf8(s.substring(0, extIdx), keepBytes)
              .replaceFirst(RegExp(r'[\s.]+$'), '');
          s = prefix.isEmpty ? defaultName(kind) : '$prefix$ext';
        } else {
          s = _truncateUtf8(s, maxUtf8Bytes);
        }
      } else {
        s = _truncateUtf8(s, maxUtf8Bytes);
      }
      s = s.replaceFirst(RegExp(r'[\s.]+$'), '');
      if (s.isEmpty) return defaultName(kind);
    }

    return s;
  }

  /// Truncates [s] so its UTF-8 encoding is at most [maxBytes] bytes without
  /// splitting any Unicode scalar value (rune).
  static String _truncateUtf8(String s, int maxBytes) {
    final buf = StringBuffer();
    var used = 0;
    for (final rune in s.runes) {
      final ch = String.fromCharCode(rune);
      final len = utf8.encode(ch).length;
      if (used + len > maxBytes) break;
      buf.write(ch);
      used += len;
    }
    return buf.toString();
  }

  static String defaultName(String kind) => switch (kind) {
        'image' => 'image.jpg',
        'video' => 'video.mp4',
        _ => 'attachment',
      };
}
