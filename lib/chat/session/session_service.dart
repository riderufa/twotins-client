import 'dart:convert';
import 'dart:typed_data';

import 'package:sqflite_sqlcipher/sqlite_api.dart';

import '../../api/api_client.dart';
import '../../crypto/device_keys.dart' show keyTypeEc, keyTypeKem;
import '../../crypto/native/api/signal.dart' show PreKeyBundleInput;
import '../../crypto/signal_store.dart';
import '../transport/api_guard.dart';

/// A device's key bundle from `POST /v1/keys/claim`.
class ClaimedDevice {
  const ClaimedDevice(this._raw);
  final Map<String, dynamic> _raw;

  String get deviceId => _raw['device_id'] as String;

  /// Base64, as the server sends it.
  String? get identityKey => _raw['identity_key'] as String?;

  /// libsignal input, or null when the device published no Kyber prekey
  /// (PQXDH needs one; there is no fallback to X3DH).
  PreKeyBundleInput? get bundle => _preKeyBundle(_raw);
}

/// A protocol, crypto or format failure while opening an incoming message
/// (never a database error, and never thrown from `persist`).
class DecryptFailure implements Exception {
  const DecryptFailure(this.cause);
  final Object cause;

  @override
  String toString() => 'DecryptFailure($cause)';
}

/// Signal sessions of this device: claiming key bundles, encrypting and
/// decrypting. Every operation runs in one [SignalStore.unit], and the
/// caller's `persist` writes its rows in the same transaction as the new
/// protocol state, so a message and the session state that produced it are
/// committed together or not at all.
class SessionService {
  SessionService({required this.store, required this.api, required this.guard});

  final SignalStore store;
  final ApiClient api;
  final ApiGuard guard;

  Future<bool> hasSession(String deviceId) => store.hasSession(deviceId);

  /// The key bundles of [userId]'s active devices (one per device).
  Future<List<ClaimedDevice>> claim(String userId) async {
    final claimed =
        await guard(() => api.authPost('/v1/keys/claim', {'user_id': userId}));
    return [
      for (final b in (claimed['devices'] as List).cast<Map<String, dynamic>>())
        ClaimedDevice(b),
    ];
  }

  /// Starts the session from [bundle] if there is none yet, encrypts
  /// [payload] into envelope ciphertext and runs [persist] with it in the
  /// same transaction.
  Future<void> encrypt(
    String deviceId,
    PreKeyBundleInput? bundle,
    Uint8List payload, {
    required Future<void> Function(Transaction t, Uint8List ciphertext) persist,
  }) =>
      store.unit<Uint8List>((u) async {
        if (bundle != null && !await u.hasSession(deviceId)) {
          await u.processPreKeyBundle(deviceId, bundle);
        }
        final ct = await u.encrypt(deviceId, payload);
        return ct.toEnvelope();
      }, persist: persist);

  /// Decrypts a Signal message of [type] from [deviceId] and turns the
  /// plaintext into [T] with [parse]; then runs [persist] in the same
  /// transaction. Failures of decrypting or parsing are [DecryptFailure]
  /// (and change no protocol state); database errors pass through.
  Future<void> decrypt<T>(
    String deviceId,
    int type,
    Uint8List body, {
    required T Function(Uint8List plain) parse,
    required Future<void> Function(Transaction t, T result) persist,
  }) =>
      decryptWithUnit<T>(
        deviceId,
        type,
        body,
        parse: parse,
        persist: (u, result) => persist(u.transaction, result),
      );

  /// Like [decrypt], but passes the active [SignalUnit] to [persist] so
  /// follow-up protocol writes (e.g. processing an incoming SKDM) commit in
  /// the exact same transaction as the 1:1 ratchet state.
  Future<void> decryptWithUnit<T>(
    String deviceId,
    int type,
    Uint8List body, {
    required T Function(Uint8List plain) parse,
    required Future<void> Function(SignalUnit u, T result) persist,
  }) =>
      store.unit<void>((u) async {
        final T parsed;
        try {
          parsed = parse(await u.decrypt(deviceId, type, body));
        } on DatabaseException {
          rethrow;
        } on Object catch (e) {
          throw DecryptFailure(e);
        }
        await persist(u, parsed);
      });

  /// Encrypts [payload] for every device in [targets] in one transaction,
  /// starting PQXDH sessions where needed, and runs [persist] with the
  /// resulting `(deviceId, ciphertext)` list in the same transaction.
  Future<void> encryptMany(
    List<(String deviceId, PreKeyBundleInput? bundle)> targets,
    Uint8List payload, {
    required Future<void> Function(
            Transaction t, List<(String deviceId, Uint8List ciphertext)> copies)
        persist,
  }) =>
      store.unit<List<(String, Uint8List)>>((u) async {
        final copies = <(String, Uint8List)>[];
        for (final (deviceId, bundle) in targets) {
          if (bundle != null && !await u.hasSession(deviceId)) {
            await u.processPreKeyBundle(deviceId, bundle);
          }
          final ct = await u.encrypt(deviceId, payload);
          copies.add((deviceId, ct.toEnvelope()));
        }
        return copies;
      }, persist: persist);
}

/// The claimed bundle (`POST /v1/keys/claim`) as libsignal input, or null
/// when the device published no Kyber prekey (`pq_prekey`).
PreKeyBundleInput? _preKeyBundle(Map<String, dynamic> b) {
  Uint8List d(Object? v) => base64Decode(v as String);
  final spk = b['signed_prekey'] as Map<String, dynamic>;
  final pq = b['pq_prekey'] as Map<String, dynamic>?;
  if (pq == null || pq['signature'] == null) return null;
  // Key types (Б-15); absent from older servers = the current suite. A bundle
  // whose identity, signed or Kyber prekey is of another suite cannot start
  // a session with this client.
  bool ok(Object? t, String want) => t == null || t == want;
  if (!ok(b['identity_key_type'], keyTypeEc) ||
      !ok(spk['key_type'], keyTypeEc) ||
      !ok(pq['key_type'], keyTypeKem)) {
    return null;
  }
  // The one-time prekey is optional in PQXDH: one of an unknown type is left
  // out and the session starts without it (rejecting the bundle would waste
  // the claimed keys on every retry).
  var otk = b['one_time_prekey'] as Map<String, dynamic>?;
  if (otk != null && !ok(otk['key_type'], keyTypeEc)) otk = null;
  return PreKeyBundleInput(
    registrationId: b['registration_id'] as int,
    deviceId: SignalStore.addressDeviceId,
    preKeyId: otk?['key_id'] as int?,
    preKeyPublic: otk == null ? null : d(otk['public_key']),
    signedPreKeyId: spk['key_id'] as int,
    signedPreKeyPublic: d(spk['public_key']),
    signedPreKeySignature: d(spk['signature']),
    kyberPreKeyId: pq['key_id'] as int,
    kyberPreKeyPublic: d(pq['public_key']),
    kyberPreKeySignature: d(pq['signature']),
    identityKey: d(b['identity_key']),
  );
}
