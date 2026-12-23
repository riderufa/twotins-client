import 'dart:convert';
import 'dart:typed_data';

import '../models.dart' show AttachmentDescriptor, AttachmentKind;

/// Envelope format version 2: ciphertext = 1 byte Signal message type
/// (2 = normal, 3 = prekey) followed by the serialized libsignal message.
/// Envelopes of any other version cannot be read by this client.
abstract final class EnvelopeFormat {
  /// Envelope (ciphertext format) version: 2 = libsignal with PQXDH.
  static const version = 2;

  /// Splits an envelope from `/v1/inbox` into the Signal message type and
  /// body. Throws [FormatException] for another version or a bad ciphertext.
  static (int type, Uint8List body) open(Map<String, dynamic> env) {
    // Version 1 (libsignal_protocol_dart, X3DH) cannot be read any more.
    if (env['version'] != version) {
      throw FormatException('unsupported envelope version ${env['version']}');
    }
    final bytes = base64Decode(env['ciphertext'] as String);
    if (bytes.isEmpty) throw const FormatException('empty ciphertext');
    return (bytes[0], Uint8List.sublistView(bytes, 1));
  }
}

/// A decrypted payload, by what the client does with it.
sealed class Payload {
  const Payload(this.rawJson);

  /// The decrypted JSON as received.
  final String rawJson;
}

/// `{"v":1,"type":"text","id":<uuid>,"body":<text>,"ts":<ms>}`
final class TextPayload extends Payload {
  const TextPayload(super.rawJson, this.id, this.body, this.ts);
  final String id;
  final String body;
  final Object? ts;
}

/// `{"v":1,"type":"read","ids":[<uuid>,...],"ts":<ms>}`
final class ReadPayload extends Payload {
  const ReadPayload(super.rawJson, this.ids, this.ts);
  final List<String> ids;
  final Object? ts;
}

/// `{"v":1,"type":"group_invite","group_id":<uuid>,"name":<text>}`
final class GroupInvitePayload extends Payload {
  const GroupInvitePayload(super.rawJson, this.groupId, this.name);
  final String groupId;
  final String name;
}

/// `{"v":1,"type":"skdm","group_id":<uuid>,"distribution_id":<uuid>,"skdm":<b64>}`
final class SkdmPayload extends Payload {
  const SkdmPayload(super.rawJson, this.groupId, this.distributionId, this.skdm);
  final String groupId;
  final String distributionId;
  final Uint8List skdm;
}

/// `{"v":1,"type":"group_text","id":<uuid>,"body":<text>,"ts":<ms>}`
final class GroupTextPayload extends Payload {
  const GroupTextPayload(super.rawJson, this.id, this.body, this.ts);
  final String id;
  final String body;
  final Object? ts;
}

/// `{"v":1,"type":"rename","id":<uuid>,"name":<text>,"ts":<ms>}`
final class RenamePayload extends Payload {
  const RenamePayload(super.rawJson, this.id, this.name, this.ts);
  final String id;
  final String name;
  final Object? ts;
}

/// `{"v":1,"type":"file","id":<uuid>,"ts":<ms>,"caption":<text?>,"att":{...}}`
final class FilePayload extends Payload {
  const FilePayload(
      super.rawJson, this.id, this.caption, this.ts, this.attachment);
  final String id;
  final String? caption;
  final Object? ts;
  final AttachmentDescriptor attachment;
}

/// `{"v":1,"type":"group_file","id":<uuid>,"ts":<ms>,"caption":<text?>,"att":{...}}`
final class GroupFilePayload extends Payload {
  const GroupFilePayload(
      super.rawJson, this.id, this.caption, this.ts, this.attachment);
  final String id;
  final String? caption;
  final Object? ts;
  final AttachmentDescriptor attachment;
}

/// A service message of a version this client does not know (`read` with
/// another `v`): skipped, no chat bubble.
final class IgnoredPayload extends Payload {
  const IgnoredPayload(super.rawJson);
}

/// An unknown type or version marked `"hidden": true`: kept, not shown.
final class HiddenPayload extends Payload {
  const HiddenPayload(super.rawJson);
}

/// Any other unknown type or version: shown as "unsupported", raw JSON kept.
final class UnsupportedPayload extends Payload {
  const UnsupportedPayload(super.rawJson, this.id, this.ts);

  /// The payload's `id` if it has one.
  final String? id;
  final Object? ts;
}

/// The JSON plaintext inside an envelope (the server never sees it).
abstract final class PayloadCodec {
  /// At most this many ids of one incoming receipt are applied.
  static const maxReceiptIds = 1000;

  /// Maximum attachment ciphertext size allowed by the server (100 MiB).
  static const maxAttachmentCiphertextSize = 100 * 1024 * 1024;
  static const _minPaddedSize = 512;
  static const _chunkSize = 65536;
  static const _headerLen = 28;
  static const _tagLen = 16;
  static const _maxCaptionLength = 16384;
  static const _maxIdLength = 128;
  static const _maxNameLength = 1024;
  static const _maxMimeLength = 255;
  static const _maxDimension = 65535;
  static const _maxDurationMs = 86400000; // 24 h
  static final _uuidRe = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  /// Padmé padded plaintext size (matches Rust `attachment_padded_size`).
  static int paddedAttachmentSize(int plaintextSize) {
    if (plaintextSize <= _minPaddedSize) return _minPaddedSize;
    final e = plaintextSize.bitLength - 1;
    final s = e.bitLength;
    final z = e - s;
    final mask = (1 << z) - 1;
    return (plaintextSize + mask) & ~mask;
  }

  /// Exact ciphertext size for [plaintextSize] (matches Rust
  /// `attachment_expected_ciphertext_size`).
  static int expectedAttachmentCiphertextSize(int plaintextSize) {
    final padded = paddedAttachmentSize(plaintextSize);
    final chunks = (padded + _chunkSize - 1) ~/ _chunkSize;
    return _headerLen + padded + chunks * _tagLen;
  }

  static Uint8List text(String id, String body, DateTime ts) => _encode({
        'v': 1,
        'type': 'text',
        'id': id,
        'body': body,
        'ts': ts.millisecondsSinceEpoch,
      });

  static Uint8List read(List<String> ids, DateTime ts) => _encode({
        'v': 1,
        'type': 'read',
        'ids': ids,
        'ts': ts.millisecondsSinceEpoch,
      });

  static Uint8List groupInvite(String groupId, String name) => _encode({
        'v': 1,
        'type': 'group_invite',
        'group_id': groupId,
        'name': name,
      });

  static Uint8List skdm(
          String groupId, String distributionId, Uint8List skdmBytes) =>
      _encode({
        'v': 1,
        'type': 'skdm',
        'group_id': groupId,
        'distribution_id': distributionId,
        'skdm': base64Encode(skdmBytes),
      });

  static Uint8List groupText(String id, String body, DateTime ts) => _encode({
        'v': 1,
        'type': 'group_text',
        'id': id,
        'body': body,
        'ts': ts.millisecondsSinceEpoch,
      });

  static Uint8List rename(String id, String name, DateTime ts) => _encode({
        'v': 1,
        'type': 'rename',
        'id': id,
        'name': name,
        'ts': ts.millisecondsSinceEpoch,
      });

  static Uint8List file(String id, AttachmentDescriptor att, DateTime ts,
          {String? caption}) =>
      _encode({
        'v': 1,
        'type': 'file',
        'id': id,
        'ts': ts.millisecondsSinceEpoch,
        if (caption != null && caption.isNotEmpty) 'caption': caption,
        'att': att.toJson(),
      });

  static Uint8List groupFile(String id, AttachmentDescriptor att, DateTime ts,
          {String? caption}) =>
      _encode({
        'v': 1,
        'type': 'group_file',
        'id': id,
        'ts': ts.millisecondsSinceEpoch,
        if (caption != null && caption.isNotEmpty) 'caption': caption,
        'att': att.toJson(),
      });

  static Uint8List _encode(Map<String, Object?> j) =>
      Uint8List.fromList(utf8.encode(jsonEncode(j)));

  /// Classifies decrypted bytes. Throws [FormatException] when they are not
  /// a UTF-8 JSON object (the message is then treated as undecryptable).
  static Payload decode(Uint8List plain) {
    final raw = utf8.decode(plain);
    final p = jsonDecode(raw);
    if (p is! Map<String, dynamic>) {
      throw const FormatException('payload is not a JSON object');
    }
    final v = p['v'];
    final type = p['type'];
    final id = p['id'];
    if (type == 'read') {
      // Any other version of `read` is a service message: no bubble.
      if (v != 1 || p['ids'] is! List) return IgnoredPayload(raw);
      return ReadPayload(
          raw,
          (p['ids'] as List).whereType<String>().take(maxReceiptIds).toList(),
          p['ts']);
    }
    if (v == 1 &&
        type == 'text' &&
        id is String &&
        id.isNotEmpty &&
        p['body'] is String) {
      return TextPayload(raw, id, p['body'] as String, p['ts']);
    }
    if (v == 1 &&
        type == 'group_invite' &&
        p['group_id'] is String &&
        (p['group_id'] as String).isNotEmpty &&
        p['name'] is String) {
      return GroupInvitePayload(
          raw, p['group_id'] as String, p['name'] as String);
    }
    if (type == 'skdm') {
      if (v != 1 ||
          p['group_id'] is! String ||
          (p['group_id'] as String).isEmpty ||
          p['distribution_id'] is! String ||
          (p['distribution_id'] as String).isEmpty ||
          p['skdm'] is! String) {
        return IgnoredPayload(raw);
      }
      final Uint8List skdmBytes;
      try {
        skdmBytes = base64Decode(p['skdm'] as String);
      } on FormatException {
        return IgnoredPayload(raw);
      }
      if (skdmBytes.isEmpty) return IgnoredPayload(raw);
      return SkdmPayload(raw, p['group_id'] as String,
          p['distribution_id'] as String, skdmBytes);
    }
    if (v == 1 &&
        type == 'group_text' &&
        id is String &&
        id.isNotEmpty &&
        p['body'] is String) {
      return GroupTextPayload(raw, id, p['body'] as String, p['ts']);
    }
    if (v == 1 &&
        type == 'rename' &&
        id is String &&
        id.isNotEmpty &&
        p['name'] is String) {
      return RenamePayload(raw, id, p['name'] as String, p['ts']);
    }
    if (v == 1 && (type == 'file' || type == 'group_file')) {
      final decoded = _decodeAttachmentPayload(p);
      if (decoded != null) {
        final (msgId, caption, att) = decoded;
        return type == 'file'
            ? FilePayload(raw, msgId, caption, p['ts'], att)
            : GroupFilePayload(raw, msgId, caption, p['ts'], att);
      }
      // Invalid descriptor: fall through to UnsupportedPayload without crashing.
    }
    if (p['hidden'] == true) return HiddenPayload(raw);
    return UnsupportedPayload(
        raw, id is String && id.isNotEmpty ? id : null, p['ts']);
  }

  static (String id, String? caption, AttachmentDescriptor att)?
      _decodeAttachmentPayload(Map<String, dynamic> p) {
    final id = p['id'];
    if (id is! String || id.isEmpty || id.length > _maxIdLength) return null;
    final rawCaption = p['caption'];
    if (rawCaption != null &&
        (rawCaption is! String || rawCaption.length > _maxCaptionLength)) {
      return null;
    }
    final att = p['att'];
    if (att is! Map<String, dynamic>) return null;

    final attId = att['id'];
    if (attId is! String || !_uuidRe.hasMatch(attId)) return null;

    final keyB64 = att['key'];
    final digestB64 = att['digest'];
    if (keyB64 is! String || digestB64 is! String) return null;
    final Uint8List key;
    final Uint8List digest;
    try {
      key = base64Decode(keyB64);
      digest = base64Decode(digestB64);
    } on FormatException {
      return null;
    }
    if (key.length != 32 || digest.length != 32) return null;

    final size = att['size'];
    if (size is! int || size < 0 || size > maxAttachmentCiphertextSize) {
      return null;
    }
    if (expectedAttachmentCiphertextSize(size) > maxAttachmentCiphertextSize) {
      return null;
    }

    final name = att['name'];
    if (name is! String || name.isEmpty || name.length > _maxNameLength) {
      return null;
    }
    final mime = att['mime'];
    if (mime is! String || mime.isEmpty || mime.length > _maxMimeLength) {
      return null;
    }
    final kindStr = att['kind'];
    final AttachmentKind kind;
    switch (kindStr) {
      case 'image':
        kind = AttachmentKind.image;
      case 'video':
        kind = AttachmentKind.video;
      case 'file':
        kind = AttachmentKind.file;
      default:
        return null;
    }

    final width = att['width'];
    if (width != null && (width is! int || width < 1 || width > _maxDimension)) {
      return null;
    }
    final height = att['height'];
    if (height != null &&
        (height is! int || height < 1 || height > _maxDimension)) {
      return null;
    }
    final durationMs = att['duration_ms'];
    if (durationMs != null &&
        (durationMs is! int || durationMs < 0 || durationMs > _maxDurationMs)) {
      return null;
    }

    return (
      id,
      rawCaption as String?,
      AttachmentDescriptor(
        id: attId,
        key: key,
        digest: digest,
        size: size,
        name: name,
        mime: mime,
        kind: kind,
        width: width as int?,
        height: height as int?,
        durationMs: durationMs as int?,
      ),
    );
  }
}
