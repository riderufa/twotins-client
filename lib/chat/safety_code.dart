import 'dart:convert';
import 'dart:typed_data';

/// The text in a safety-number QR code: a prefix and the scannable bytes in
/// base64 (QR libraries handle text more reliably than raw bytes).
abstract final class SafetyCode {
  static const _prefix = 'msgr-sn:';

  static String encode(Uint8List scannable) =>
      '$_prefix${base64Encode(scannable)}';

  /// The scannable bytes, or null if [text] is not such a code.
  static Uint8List? decode(String text) {
    final t = text.trim();
    if (!t.startsWith(_prefix)) return null;
    try {
      return base64Decode(t.substring(_prefix.length));
    } on FormatException {
      return null;
    }
  }

  /// 60 digits as 12 groups of 5.
  static List<String> groups(String digits) => [
        for (var i = 0; i < digits.length; i += 5)
          digits.substring(i, (i + 5).clamp(0, digits.length)),
      ];
}

/// What scanning the contact's code did.
enum ScanResult {
  /// The codes match: the key shown was confirmed and marked verified.
  verified,

  /// The codes differ: nothing changed.
  mismatch,

  /// Not a safety-number code (or another version): nothing changed.
  badCode,

  /// The codes match, but the contact changed since the screen showed it:
  /// nothing changed; the screen shows the new state.
  changed,
}
