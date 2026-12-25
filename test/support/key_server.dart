import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/native/api/signal.dart';
import 'package:messenger/crypto/signal_store.dart';

/// The key endpoints of the server for one device, in memory, with the same
/// semantics as the server: `/v1/keys/count`,
/// `/v1/keys/publish` (idempotent ids, `batch_id`, all-or-nothing
/// `prekey_limit`) and a claim that pops the lowest ids.
class FakeKeyServer {
  FakeKeyServer(DeviceKeyMaterial registered, {this.limit = 500}) {
    signed = registered.signedPrekey.toApi(keyTypeEc);
    lastResort = registered.kyberLastResort.toApi(keyTypeKem);
    for (final k in registered.prekeys) {
      ec[k.id] = k.toApi(keyTypeEc);
    }
    for (final k in registered.kyberPrekeys) {
      kem[k.id] = k.toApi(keyTypeKem);
    }
    identityKey = registered.identityPublicKey;
    registrationId = registered.registrationId;
  }

  int limit;
  late Uint8List identityKey;
  late int registrationId;
  late Map<String, dynamic> signed;
  late Map<String, dynamic> lastResort;
  final ec = <int, Map<String, dynamic>>{};
  final kem = <int, Map<String, dynamic>>{};
  String? lastBatch;

  /// Every publish request body that reached the server.
  final publishes = <Map<String, dynamic>>[];
  int countRequests = 0;

  /// Next publish: `network` (never arrives), `lost` (applied, response
  /// lost) or `limit` (rejected with prekey_limit regardless of counts).
  final failPublish = <String>[];

  /// Awaited before answering `/v1/keys/count`.
  Future<void> Function()? onCount;

  /// Counts reported instead of the real ones, one per count request (to
  /// simulate a race with another publish).
  final countOverrides = <Map<String, int>>[];

  Map<String, int> get counts =>
      {'one_time_prekeys': ec.length, 'pq_one_time_prekeys': kem.length};

  ApiClient api({String userId = 'user', String deviceId = 'device'}) =>
      ApiClient(
        baseUrl: 'https://api.example.test',
        httpClient: MockClient(handle),
        onTokens: (_) async {},
      )..restore(SessionTokens(
          accessToken: 'tok',
          accessExpiresAt: DateTime.now().add(const Duration(days: 365)),
          refreshToken: 'ref',
          refreshExpiresAt: DateTime.now().add(const Duration(days: 365)),
          userId: userId,
          deviceId: deviceId,
        ));

  /// Answers one request to the key endpoints (to combine with other fakes).
  Future<http.Response> handle(http.Request req) async {
    switch (req.url.path) {
      case '/v1/keys/count':
        countRequests++;
        await onCount?.call();
        return _json(countOverrides.isEmpty ? counts : countOverrides.removeAt(0));
      case '/v1/keys/publish':
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final fail = failPublish.isEmpty ? null : failPublish.removeAt(0);
        if (fail == 'network') throw http.ClientException('offline');
        publishes.add(body);
        if (fail == 'limit') return _error(400, 'prekey_limit');
        final r = _publish(body);
        if (fail == 'lost') throw http.ClientException('connection reset');
        return r;
    }
    return _error(404, 'not_found');
  }

  http.Response _publish(Map<String, dynamic> b) {
    if (b['batch_id'] != null && b['batch_id'] == lastBatch) return _json(counts);
    List<Map<String, dynamic>> list(String k) =>
        (b[k] as List? ?? const []).cast<Map<String, dynamic>>();
    final replace = b['replace_one_time'] == true;
    final newEc = replace ? <int, Map<String, dynamic>>{} : {...ec};
    final newKem = replace ? <int, Map<String, dynamic>>{} : {...kem};
    for (final k in list('one_time_prekeys')) {
      newEc.putIfAbsent(k['key_id'] as int, () => k);
    }
    for (final k in list('pq_one_time_prekeys')) {
      newKem.putIfAbsent(k['key_id'] as int, () => k);
    }
    if (newEc.length > limit || newKem.length > limit) {
      return _error(400, 'prekey_limit');
    }
    ec
      ..clear()
      ..addAll(newEc);
    kem
      ..clear()
      ..addAll(newKem);
    if (b['signed_prekey'] != null) signed = b['signed_prekey'] as Map<String, dynamic>;
    if (b['pq_last_resort_prekey'] != null) {
      lastResort = b['pq_last_resort_prekey'] as Map<String, dynamic>;
    }
    lastBatch = b['batch_id'] as String?;
    return _json(counts);
  }

  /// Takes keys out like `POST /v1/keys/claim` (lowest ids first).
  void drain(int n) {
    for (var i = 0; i < n; i++) {
      if (ec.isNotEmpty) ec.remove((ec.keys.toList()..sort()).first);
      if (kem.isNotEmpty) kem.remove((kem.keys.toList()..sort()).first);
    }
  }

  /// A claimed bundle as libsignal input; [lastResort] uses the last-resort
  /// Kyber prekey even if one-time ones are left.
  PreKeyBundleInput claim({bool lastResort = false}) {
    Map<String, dynamic>? pop(Map<int, Map<String, dynamic>> m) {
      if (m.isEmpty) return null;
      return m.remove((m.keys.toList()..sort()).first);
    }

    final otk = pop(ec);
    final pq = (!lastResort ? pop(kem) : null) ?? this.lastResort;
    Uint8List d(Object? v) => base64Decode(v as String);
    return PreKeyBundleInput(
      registrationId: registrationId,
      deviceId: SignalStore.addressDeviceId,
      preKeyId: otk?['key_id'] as int?,
      preKeyPublic: otk == null ? null : d(otk['public_key']),
      signedPreKeyId: signed['key_id'] as int,
      signedPreKeyPublic: d(signed['public_key']),
      signedPreKeySignature: d(signed['signature']),
      kyberPreKeyId: pq['key_id'] as int,
      kyberPreKeyPublic: d(pq['public_key']),
      kyberPreKeySignature: d(pq['signature']),
      identityKey: identityKey,
    );
  }

  static http.Response _json(Object body) => http.Response(jsonEncode(body), 200);

  static http.Response _error(int status, String code) => http.Response(
      jsonEncode({
        'error': {'code': code, 'message': code}
      }),
      status);
}
