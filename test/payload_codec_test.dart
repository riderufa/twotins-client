import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:messenger/chat/codec/payload_codec.dart';

Uint8List _bytes(Object json) => Uint8List.fromList(utf8.encode(jsonEncode(json)));

void main() {
  group('PayloadCodec', () {
    test('text and read receipt round-trip', () {
      final ts = DateTime.fromMillisecondsSinceEpoch(1765700000000);
      final text = PayloadCodec.decode(PayloadCodec.text('id-1', 'привет', ts));
      expect(text, isA<TextPayload>());
      text as TextPayload;
      expect((text.id, text.body, text.ts), ('id-1', 'привет', ts.millisecondsSinceEpoch));

      final read = PayloadCodec.decode(PayloadCodec.read(['a', 'b'], ts));
      expect(read, isA<ReadPayload>());
      expect((read as ReadPayload).ids, ['a', 'b']);
      expect(jsonDecode(utf8.decode(PayloadCodec.read(['a'], ts))),
          {'v': 1, 'type': 'read', 'ids': ['a'], 'ts': ts.millisecondsSinceEpoch});
    });

    test('unknown type or version: unsupported, keeping the raw JSON and id', () {
      final raw = {'v': 1, 'type': 'sticker', 'id': 's-1', 'ts': 5};
      final p = PayloadCodec.decode(_bytes(raw));
      expect(p, isA<UnsupportedPayload>());
      p as UnsupportedPayload;
      expect(p.id, 's-1');
      expect(jsonDecode(p.rawJson), raw);
      // A text of a future version is not shown as text.
      expect(PayloadCodec.decode(_bytes({'v': 2, 'type': 'text', 'id': 'x', 'body': 'b'})),
          isA<UnsupportedPayload>());
      // A text without an id cannot be stored as such.
      expect(
          (PayloadCodec.decode(_bytes({'v': 1, 'type': 'text', 'body': 'b'}))
                  as UnsupportedPayload)
              .id,
          isNull);
    });

    test('hidden unknown payloads and receipts of another version are not shown', () {
      expect(PayloadCodec.decode(_bytes({'v': 1, 'type': 'typing', 'hidden': true})),
          isA<HiddenPayload>());
      expect(PayloadCodec.decode(_bytes({'v': 2, 'type': 'read', 'ids': ['a']})),
          isA<IgnoredPayload>());
      expect(PayloadCodec.decode(_bytes({'v': 1, 'type': 'read', 'ids': 'a'})),
          isA<IgnoredPayload>());
    });

    test('an incoming receipt applies at most maxReceiptIds string ids', () {
      final ids = [for (var i = 0; i < 1500; i++) 'id-$i', 7, null];
      final p = PayloadCodec.decode(_bytes({'v': 1, 'type': 'read', 'ids': ids}))
          as ReadPayload;
      expect(p.ids, hasLength(PayloadCodec.maxReceiptIds));
      expect(p.ids.first, 'id-0');
    });

    test('not a UTF-8 JSON object: FormatException', () {
      expect(() => PayloadCodec.decode(_bytes([1, 2])), throwsFormatException);
      expect(() => PayloadCodec.decode(Uint8List.fromList([0xff, 0xfe])),
          throwsFormatException);
      expect(() => PayloadCodec.decode(Uint8List.fromList(utf8.encode('{'))),
          throwsFormatException);
    });
  });

  group('EnvelopeFormat', () {
    test('version 2: Signal message type and body', () {
      final (type, body) = EnvelopeFormat.open(
          {'version': 2, 'ciphertext': base64Encode([3, 7, 8])});
      expect(type, 3);
      expect(body, [7, 8]);
    });

    test('another version or an empty ciphertext cannot be opened', () {
      expect(() => EnvelopeFormat.open({'version': 1, 'ciphertext': base64Encode([3, 1])}),
          throwsFormatException);
      expect(() => EnvelopeFormat.open({'version': 2, 'ciphertext': ''}),
          throwsFormatException);
      expect(() => EnvelopeFormat.open({'version': 2, 'ciphertext': '%%%'}),
          throwsFormatException);
    });
  });
}
