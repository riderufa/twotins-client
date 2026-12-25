import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../api/api_client.dart';

/// Legacy shared secure-storage keys from builds before per-account storage.
/// Removed best-effort on launch so stale private keys do not linger on disk.
const legacySharedStorageKeys = [
  'auth.device',
  'e2ee.keys.active',
  'e2ee.keys.pending',
];

/// Deletes legacy shared secure-storage entries best-effort. A failure on one
/// key does not block deleting the others or starting the app and is retried on
/// the next launch.
Future<void> deleteLegacySharedKeys(KeyValueStore kv) async {
  for (final key in legacySharedStorageKeys) {
    try {
      await kv.write(key, null);
    } on Object catch (e, st) {
      if (kDebugMode) {
        debugPrint('deleteLegacySharedKeys($key) failed: $e\n$st');
      }
    }
  }
}

/// Decodes a WebAuthn `userHandle` / `user.id` string (base64url or standard
/// base64, with or without `=` padding) into raw bytes, or returns `null` if
/// missing, empty, or malformed.
Uint8List? decodeUserHandleBytes(Object? raw) {
  if (raw is! String) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final normalized = trimmed.replaceAll('+', '-').replaceAll('/', '_');
  final pad = (4 - normalized.length % 4) % 4;
  try {
    final bytes =
        base64Url.decode(normalized.padRight(normalized.length + pad, '='));
    return bytes.isEmpty ? null : bytes;
  } on FormatException {
    return null;
  }
}

/// Canonical unpadded base64url representation of a WebAuthn `userHandle`'s raw
/// bytes, so handles encoded with different padding or alphabets match iff
/// their underlying bytes are equal.
String? canonicalUserHandle(Object? raw) {
  final bytes = decodeUserHandleBytes(raw);
  if (bytes == null) return null;
  return base64Url.encode(bytes).replaceAll('=', '');
}

/// Key-value storage for secrets. Production: Keychain / Android Keystore.
abstract class KeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String? value);
  Future<void> deleteAll();
}

class PlatformSecureStore implements KeyValueStore {
  PlatformSecureStore([FlutterSecureStorage? storage])
      : _s = storage ?? defaultStorage;

  /// Default platform storage configuration:
  /// - iOS: `first_unlock_this_device` so E2EE identity is never migrated to a
  ///   new phone via backups.
  /// - Android: `resetOnError: false` so a Keystore or decryption failure
  ///   throws instead of silently deleting the key and returning `null` (which
  ///   would cause startup install reconciliation to wipe the whole device or
  ///   silently drop `db.key.*` / E2EE keys).
  static const defaultStorage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
    aOptions: AndroidOptions(
      resetOnError: false,
    ),
  );

  final FlutterSecureStorage _s;

  @override
  Future<String?> read(String key) => _s.read(key: key);

  @override
  Future<void> write(String key, String? value) =>
      value == null ? _s.delete(key: key) : _s.write(key: key, value: value);

  @override
  Future<void> deleteAll() => _s.deleteAll();
}

class MemoryStore implements KeyValueStore {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String? value) async =>
      value == null ? data.remove(key) : data[key] = value;
  @override
  Future<void> deleteAll() async => data.clear();
}

/// The device this phone is registered as. Survives sign-out so that signing in
/// again on the same phone binds the session to the device right away.
class DeviceCredentials {
  const DeviceCredentials(
    this.userId,
    this.deviceId,
    this.deviceSecret, {
    this.identityKey,
  });
  final String userId;
  final String deviceId;
  final String deviceSecret;

  /// Standard base64 of the public identity key this device was registered
  /// with; null for records written by builds before this field was added.
  final String? identityKey;
}

/// Marker persisted in secure storage before sending `POST /v1/me/delete`.
///
/// If the response is lost or the app is killed mid-deletion, the next launch
/// checks [confirmed]:
/// - `false`: outcome is unknown; probe the server to see whether the account
///   is still alive or was deleted (within 24 hours).
/// - `true`: deletion was confirmed on the server; finish wiping local data
///   for [userId] and clear this marker last.
///
/// [id] uniquely identifies one deletion attempt so a stale reconciliation
/// never clears a newer marker. [sessionId] binds an unconfirmed marker to
/// the exact login session that sent `POST /v1/me/delete`, surviving token
/// rotations of that session while rejecting any different session.
class PendingDeletion {
  const PendingDeletion(
    this.userId,
    this.requestedAt, {
    this.id = '',
    this.sessionId,
    this.confirmed = false,
  });

  factory PendingDeletion.fromJson(Map<String, dynamic> j) => PendingDeletion(
        j['user_id'] as String,
        DateTime.parse(j['requested_at'] as String),
        id: j['id'] as String? ?? '',
        sessionId: j['session_id'] as String?,
        confirmed: j['confirmed'] == true,
      );

  final String id;
  final String userId;
  final DateTime requestedAt;
  final String? sessionId;
  final bool confirmed;

  PendingDeletion markConfirmed() => PendingDeletion(
        userId,
        requestedAt,
        id: id,
        sessionId: sessionId,
        confirmed: true,
      );

  Map<String, dynamic> toJson() => {
        if (id.isNotEmpty) 'id': id,
        'user_id': userId,
        'requested_at': requestedAt.toUtc().toIso8601String(),
        if (sessionId != null) 'session_id': sessionId,
        'confirmed': confirmed,
      };
}

/// Typed access to what the auth layer keeps on the phone.
class AuthStore {
  AuthStore(this._kv);
  final KeyValueStore _kv;

  static const _session = 'auth.session';
  static const _pendingDeletion = 'auth.pending_deletion';
  static const _passkeyHandles = 'auth.passkey_handles';

  static String deviceKey(String userId) => 'auth.device.$userId';

  Future<SessionTokens?> loadSession() async {
    final s = await _kv.read(_session);
    if (s == null) return null;
    try {
      return SessionTokens.fromJson(jsonDecode(s) as Map<String, dynamic>);
    } on Object {
      return null;
    }
  }

  Future<void> saveSession(SessionTokens? t) =>
      _kv.write(_session, t == null ? null : jsonEncode(t.toJson()));

  Future<DeviceCredentials?> loadDevice(String userId) async {
    if (userId.isEmpty) {
      throw ArgumentError.value(userId, 'userId', 'must not be empty');
    }
    final s = await _kv.read(deviceKey(userId));
    if (s == null) return null;
    try {
      final j = jsonDecode(s) as Map<String, dynamic>;
      final storedUserId = j['user_id'] as String?;
      final deviceId = j['device_id'] as String?;
      final deviceSecret = j['device_secret'] as String?;
      if (storedUserId != userId ||
          deviceId == null ||
          deviceId.isEmpty ||
          deviceSecret == null ||
          deviceSecret.isEmpty) {
        return null;
      }
      final rawIdentityKey = j['identity_key'];
      final identityKey = rawIdentityKey is String && rawIdentityKey.isNotEmpty
          ? rawIdentityKey
          : null;
      return DeviceCredentials(
        storedUserId!,
        deviceId,
        deviceSecret,
        identityKey: identityKey,
      );
    } on Object {
      return null;
    }
  }

  Future<void> saveDevice(DeviceCredentials d) {
    if (d.userId.isEmpty) {
      throw ArgumentError.value(d.userId, 'userId', 'must not be empty');
    }
    return _kv.write(
      deviceKey(d.userId),
      jsonEncode({
        'user_id': d.userId,
        'device_id': d.deviceId,
        'device_secret': d.deviceSecret,
        if (d.identityKey != null && d.identityKey!.isNotEmpty)
          'identity_key': d.identityKey,
      }),
    );
  }

  Future<void> clearDevice(String userId) {
    if (userId.isEmpty) {
      throw ArgumentError.value(userId, 'userId', 'must not be empty');
    }
    return _kv.write(deviceKey(userId), null);
  }

  Future<Map<String, String>> _loadPasskeyHandles() async {
    final s = await _kv.read(_passkeyHandles);
    if (s == null) return <String, String>{};
    try {
      final decoded = jsonDecode(s);
      if (decoded is! Map) return <String, String>{};
      final out = <String, String>{};
      for (final entry in decoded.entries) {
        final k = canonicalUserHandle(entry.key);
        final v = entry.value;
        if (k != null && v is String && v.isNotEmpty) {
          out[k] = v;
        }
      }
      return out;
    } on Object {
      return <String, String>{};
    }
  }

  Future<void> _savePasskeyHandles(Map<String, String> map) =>
      _kv.write(_passkeyHandles, map.isEmpty ? null : jsonEncode(map));

  /// Remembers that a passkey with WebAuthn `userHandle` [rawHandle] belongs
  /// to [userId]. Handles are normalized by decoded bytes so base64url /
  /// padding differences still match.
  Future<void> savePasskeyHandle(Object? rawHandle, String userId) async {
    final canonical = canonicalUserHandle(rawHandle);
    if (canonical == null || userId.isEmpty) return;
    final map = await _loadPasskeyHandles();
    if (map[canonical] == userId) return;
    map[canonical] = userId;
    await _savePasskeyHandles(map);
  }

  /// Looks up the `user_id` previously recorded for WebAuthn `userHandle`
  /// [rawHandle] (comparing raw bytes), or `null` if unknown.
  Future<String?> findUserIdByPasskeyHandle(Object? rawHandle) async {
    final canonical = canonicalUserHandle(rawHandle);
    if (canonical == null) return null;
    final map = await _loadPasskeyHandles();
    return map[canonical];
  }

  /// Removes all remembered `userHandle` mappings belonging to [userId].
  Future<void> clearPasskeyHandles(String userId) async {
    if (userId.isEmpty) return;
    final map = await _loadPasskeyHandles();
    final before = map.length;
    map.removeWhere((_, uid) => uid == userId);
    if (map.length != before) {
      await _savePasskeyHandles(map);
    }
  }

  Future<PendingDeletion?> loadPendingDeletion() async {
    final s = await _kv.read(_pendingDeletion);
    if (s == null) return null;
    try {
      return PendingDeletion.fromJson(jsonDecode(s) as Map<String, dynamic>);
    } on Object {
      return null;
    }
  }

  Future<void> savePendingDeletion(PendingDeletion? p) => _kv.write(
      _pendingDeletion, p == null ? null : jsonEncode(p.toJson()));
}

/// Per-account user preferences stored locally.
class SettingsStore {
  SettingsStore(this._kv);
  final KeyValueStore _kv;

  static String _readReceiptsKey(String userId) => 'pref.read_receipts.$userId';

  /// Enabled by default (symmetric: turning off stops both sending and seeing).
  Future<bool> readReceiptsEnabled(String userId) async =>
      (await _kv.read(_readReceiptsKey(userId))) != '0';

  Future<void> setReadReceiptsEnabled(String userId, bool enabled) =>
      _kv.write(_readReceiptsKey(userId), enabled ? '1' : '0');

  /// Deletes all per-account local preferences for [userId].
  Future<void> clearAccountSettings(String userId) =>
      _kv.write(_readReceiptsKey(userId), null);

  static const _pushPermissionAskedKey = 'pref.push_permission_asked';

  /// Whether the OS notification permission prompt has already been shown for
  /// this app installation (not reset on sign-out).
  Future<bool> pushPermissionAsked() async =>
      (await _kv.read(_pushPermissionAskedKey)) == '1';

  Future<void> markPushPermissionAsked() =>
      _kv.write(_pushPermissionAskedKey, '1');

  // The legacy marker could be set on iOS before native permission support.
  Future<bool> iosPushPermissionAsked() async =>
      (await _kv.read('pref.ios_push_permission_asked')) == '1';

  Future<void> markIosPushPermissionAsked() =>
      _kv.write('pref.ios_push_permission_asked', '1');
}
