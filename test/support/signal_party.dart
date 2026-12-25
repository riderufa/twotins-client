import 'dart:convert';
import 'dart:typed_data';

import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/native/api/signal.dart';
import 'package:messenger/crypto/signal_store.dart';
import 'package:messenger/storage/app_db.dart';
import 'package:messenger/storage/secure_store.dart';

import 'test_db.dart';

/// One device in crypto tests: secure storage, account database, Signal
/// store and chat repository, without a server.
class Party {
  Party(this.userId, this.deviceId, this.dir) : kv = MemoryStore();
  final String userId;
  final String deviceId;
  final String dir;
  final MemoryStore kv;
  late AppDb db;
  late SignalStore store;
  late ChatRepository repo;

  /// The material registered with the "server" (all public keys).
  late DeviceKeyMaterial keys;
  int _ecClaimed = 0;
  int _kemClaimed = 0;

  Future<void> init() async {
    final ks = DeviceKeyStore(kv, userId);
    keys = await ks.pendingOrGenerate();
    await ks.activate(keys);
    await open();
  }

  Future<void> open() async {
    db = await AppDb.open(
        userId: userId, secrets: kv, opener: ffiOpener, directory: dir);
    store = await SignalStore.open(db.db, deviceId, DeviceKeyStore(kv, userId));
    repo = ChatRepository(db.db);
  }

  Future<void> close() async {
    await repo.dispose();
    await db.close();
  }

  /// Makes [other] a contact, with its key as the server reports it.
  Future<void> addContact(Party other, {Uint8List? identityKey}) =>
      repo.upsertContact({
        'user_id': other.userId,
        'display_name': other.userId,
        'devices': [
          {
            'device_id': other.deviceId,
            'identity_key':
                base64Encode(identityKey ?? other.keys.identityPublicKey),
          }
        ],
      });

  /// The `POST /v1/keys/claim` answer: one bundle per active device (one here).
  Map<String, dynamic> claimResponse({bool pq = true}) => {
        'user_id': userId,
        'devices': [claim(pq: pq)],
      };

  /// The bundle of this device in a `POST /v1/keys/claim` answer, handing out one-time
  /// keys in order like the server. [pq]: false = a device without Kyber
  /// prekeys; [lastResort]: true = one-time Kyber prekeys are used up.
  Map<String, dynamic> claim(
      {bool oneTime = true, bool pq = true, bool lastResort = false}) {
    final ec = oneTime && _ecClaimed < keys.prekeys.length
        ? keys.prekeys[_ecClaimed++]
        : null;
    KeyRecord? kem;
    var isLastResort = false;
    if (pq) {
      if (!lastResort && _kemClaimed < keys.kyberPrekeys.length) {
        kem = keys.kyberPrekeys[_kemClaimed++];
      } else {
        kem = keys.kyberLastResort;
        isLastResort = true;
      }
    }
    return {
      'device_id': deviceId,
      'registration_id': keys.registrationId,
      'identity_key': base64Encode(keys.identityPublicKey),
      'identity_key_type': keyTypeEc,
      'signed_prekey': keys.signedPrekey.toApi(keyTypeEc),
      'one_time_prekey': ec?.toApi(keyTypeEc),
      'pq_prekey': kem == null
          ? null
          : {...kem.toApi(keyTypeKem), 'last_resort': isLastResort},
      'device_created_at': DateTime.now().toUtc().toIso8601String(),
    };
  }

  /// [claim] as libsignal input.
  PreKeyBundleInput bundle(
      {bool oneTime = true, bool lastResort = false}) {
    final b = claim(oneTime: oneTime, lastResort: lastResort);
    Uint8List d(Object? v) => base64Decode(v as String);
    final spk = b['signed_prekey'] as Map<String, dynamic>;
    final otk = b['one_time_prekey'] as Map<String, dynamic>?;
    final pq = b['pq_prekey'] as Map<String, dynamic>;
    return PreKeyBundleInput(
      registrationId: keys.registrationId,
      deviceId: SignalStore.addressDeviceId,
      preKeyId: otk?['key_id'] as int?,
      preKeyPublic: otk == null ? null : d(otk['public_key']),
      signedPreKeyId: spk['key_id'] as int,
      signedPreKeyPublic: d(spk['public_key']),
      signedPreKeySignature: d(spk['signature']),
      kyberPreKeyId: pq['key_id'] as int,
      kyberPreKeyPublic: d(pq['public_key']),
      kyberPreKeySignature: d(pq['signature']),
      identityKey: keys.identityPublicKey,
    );
  }

  /// Encrypts [text] for [to] into envelope ciphertext, starting a PQXDH
  /// session from a fresh bundle when there is none.
  Future<Uint8List> encryptFor(Party to, String text,
      {PreKeyBundleInput? bundle}) {
    return store.unit((u) async {
      if (!await u.hasSession(to.deviceId)) {
        await u.processPreKeyBundle(to.deviceId, bundle ?? to.bundle());
      }
      final ct = await u.encrypt(to.deviceId, Uint8List.fromList(utf8.encode(text)));
      return ct.toEnvelope();
    });
  }

  /// Decrypts envelope ciphertext from [from].
  Future<String> decryptFrom(Party from, Uint8List envelope) => store.unit(
      (u) async => utf8.decode(await u.decrypt(
          from.deviceId, envelope[0], Uint8List.sublistView(envelope, 1))));
}
