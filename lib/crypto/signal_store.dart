import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:sqflite_sqlcipher/sqlite_api.dart';
import 'package:uuid/uuid.dart';

import 'device_keys.dart';
import 'native/api/signal.dart' as native;
import 'native/store.dart';
import 'signal_errors.dart';

/// A Signal message ready for an envelope.
class SignalCiphertext {
  const SignalCiphertext(this.type, this.body);

  /// [SignalStore.whisperType] or [SignalStore.prekeyType].
  final int type;
  final Uint8List body;

  /// Envelope ciphertext: one type byte, then the serialized message.
  Uint8List toEnvelope() => Uint8List.fromList([type, ...body]);
}

/// Signal protocol store on the account database, for libsignal (Rust).
///
/// Crypto work runs inside [unit]: one unit at a time, inside one SQLite
/// transaction. Each operation reads the rows it needs (session, identity,
/// prekeys) into a snapshot, libsignal runs on it in one FFI call, and the
/// resulting state change is written in the same transaction. The caller's
/// own rows (the message, the outbox entry, the dedup mark) are written by
/// `persist` in that transaction too. If anything fails, the transaction is
/// rolled back, so the stored ratchet state can never get ahead of or behind
/// the stored messages.
///
/// Addresses: `ProtocolAddress(name = the device UUID from the server,
/// device_id = 1)`. One device per account in the MVP; the UUID changes when
/// the account moves to a new phone.
class SignalStore {
  SignalStore._(this._db, this.localName, this._identityKeyPair,
      this._registrationId);

  final Database _db;

  /// This phone's device UUID: the local protocol address name.
  final String localName;
  final Uint8List _identityKeyPair;
  final int _registrationId;
  Future<void> _tail = Future.value();

  static const addressDeviceId = 1;
  static const whisperType = 2;
  static const prekeyType = 3;

  /// `kv` keys with the next free key ids (for replenishing, Ф-13).
  static const nextPrekeyIdKey = 'next_prekey_id';
  static const nextKyberPrekeyIdKey = 'next_kyber_prekey_id';
  static const nextSignedPrekeyIdKey = 'next_signed_prekey_id';

  /// `kv`: when the signed and last-resort prekeys were last replaced
  /// (ms since epoch, set when the new keys are stored locally).
  static const keysRotatedAtKey = 'keys_rotated_at';

  /// `kv`: the key batch stored locally but not yet confirmed by
  /// `POST /v1/keys/publish` (its request body as JSON, with `batch_id`).
  static const pendingKeyUploadKey = 'pending_key_upload';

  /// `kv`: set on re-import (database lost while secure storage survived) so
  /// the first publish replaces all one-time prekeys on the server
  /// (`replace_one_time: true`). Cleared only after a 200 response to a batch
  /// carrying `replace_one_time: true`.
  static const replaceOneTimePrekeysKey = 'replace_one_time_prekeys';

  /// Key ids are u32 in libsignal; like Signal, they stay below 2^24 and
  /// wrap around to 1, skipping ids still in use.
  static const maxKeyId = 0xFFFFFF;

  static const _protocolTables = [
    'kv',
    'prekeys',
    'signed_prekeys',
    'kyber_prekeys',
    'kyber_used_base_keys',
    'sessions',
    'identities',
    'sender_keys',
  ];

  /// Opens the store for this phone's device. On first open (or after the
  /// device was replaced) imports the keys created at device registration;
  /// protocol state of an older device is dropped, contacts and messages stay.
  static Future<SignalStore> open(
      Database db, String deviceId, DeviceKeyStore keys) async {
    final row = await db.query('kv', where: 'key = ?', whereArgs: ['device_id']);
    final storedDevice =
        row.isEmpty ? null : String.fromCharCodes(row.first['value'] as Uint8List);
    if (storedDevice != deviceId) {
      final m = await keys.active();
      if (m == null) {
        throw StateError('device keys are missing');
      }
      // First import right after registration has all one-time keys in secure
      // storage and no prior publish: the server holds those exact keys. Any
      // later import (lost database) lacks the one-time private keys that the
      // server may still hand out, so the first publish replaces them all.
      final needsReplace = m.prekeys.isEmpty ||
          m.kyberPrekeys.isEmpty ||
          m.nextPrekeyId != null;
      await db.transaction((t) async {
        for (final table in _protocolTables) {
          await t.delete(table);
        }
        Future<void> kv(String key, Object value) => t.insert('kv', {
              'key': key,
              'value': value is Uint8List
                  ? value
                  : Uint8List.fromList(value.toString().codeUnits),
            });
        await kv('device_id', deviceId);
        await kv('identity', m.identityKeyPair);
        await kv('registration_id', m.registrationId);
        await t.insert('signed_prekeys',
            {'id': m.signedPrekey.id, 'record': m.signedPrekey.record});
        // Replaced by the last rotation, which may not have reached the
        // server: kept as not retired. The next run rotates (see below) and
        // retires both once the server has the new keys, so they live out the
        // full grace period from then.
        final prevSigned = m.previousSignedPrekey;
        if (prevSigned != null && prevSigned.id != m.signedPrekey.id) {
          await t.insert('signed_prekeys',
              {'id': prevSigned.id, 'record': prevSigned.record});
        }
        for (final pk in m.prekeys) {
          await t.insert('prekeys', {'id': pk.id, 'record': pk.record});
        }
        for (final k in m.kyberPrekeys) {
          await t.insert('kyber_prekeys',
              {'id': k.id, 'record': k.record, 'is_last_resort': 0});
        }
        await t.insert('kyber_prekeys', {
          'id': m.kyberLastResort.id,
          'record': m.kyberLastResort.record,
          'is_last_resort': 1,
        });
        final prevLast = m.previousKyberLastResort;
        if (prevLast != null && prevLast.id != m.kyberLastResort.id) {
          await t.insert('kyber_prekeys', {
            'id': prevLast.id,
            'record': prevLast.record,
            'is_last_resort': 1,
          });
        }
        // Next free ids: as recorded before the last publish, so a re-import
        // never reuses a published id (also after a wrap-around). Without a
        // publish yet: never below the first batch, because a re-import after
        // the one-time keys were dropped from secure storage must not reuse
        // published ids either.
        int next(Iterable<int> ids, int atLeast) =>
            ids.fold(atLeast - 1, (a, b) => a > b ? a : b) + 1;
        await kv(
            nextPrekeyIdKey,
            m.nextPrekeyId ??
                next(m.prekeys.map((k) => k.id),
                    DeviceKeyStore.firstPrekeyId + DeviceKeyStore.oneTimePrekeyCount));
        await kv(
            nextKyberPrekeyIdKey,
            m.nextKyberPrekeyId ??
                next([
                  ...m.kyberPrekeys.map((k) => k.id),
                  m.kyberLastResort.id,
                  if (prevLast != null) prevLast.id,
                ], DeviceKeyStore.kyberLastResortId + 1));
        await kv(
            nextSignedPrekeyIdKey,
            m.nextSignedPrekeyId ??
                next([m.signedPrekey.id, if (prevSigned != null) prevSigned.id],
                    DeviceKeyStore.signedPrekeyId + 1));
        // Right after registration the server has exactly these keys: the
        // next rotation is due one period from now. After a re-import the
        // server may hand out older keys: rotate and replace one-time prekeys
        // on the next run, so the server and this database agree again and the
        // old signed keys get their retirement time.
        if (needsReplace) {
          await kv(replaceOneTimePrekeysKey, 1);
        }
        await kv(
            keysRotatedAtKey,
            needsReplace || m.nextSignedPrekeyId != null
                ? 0
                : DateTime.now().millisecondsSinceEpoch);
      });
    }
    // One-time private keys now live only in the database, where they are
    // deleted as they get used. Run on every open so a crash between import
    // and cleanup does not leave one-time private keys in secure storage.
    await keys.dropActivePrekeys();
    final kv = {
      for (final r in await db.query('kv'))
        r['key'] as String: r['value'] as Uint8List,
    };
    return SignalStore._(
      db,
      deviceId,
      kv['identity']!,
      int.parse(String.fromCharCodes(kv['registration_id']!)),
    );
  }

  /// Whether a session with [remoteName] is stored (committed state).
  Future<bool> hasSession(String remoteName) async => (await _db.query(
          'sessions',
          columns: ['address'],
          where: 'address = ?',
          whereArgs: [_addr(remoteName)]))
      .isNotEmpty;

  /// The user accepted [key] for [remoteName]: if another identity key is
  /// stored for that device, drop it together with its session, so the next
  /// message starts a new session with the accepted key.
  Future<void> acceptIdentity(String remoteName, Uint8List key) =>
      _db.transaction((t) => resetIdentity(t, remoteName, key));

  /// [acceptIdentity] inside the caller's transaction [t] (e.g. together
  /// with confirming a contact's key): drops a stored identity of
  /// [remoteName] other than [key], and then its session.
  static Future<void> resetIdentity(
      DatabaseExecutor t, String remoteName, Uint8List key) async {
    final addr = _addr(remoteName);
    final stale = await t.delete('identities',
        where: 'address = ? AND key != ?', whereArgs: [addr, key]);
    if (stale > 0) {
      await t.delete('sessions', where: 'address = ?', whereArgs: [addr]);
    }
  }

  /// The identity key a PreKey message of [type] presents, or null (another
  /// type, or not parseable).
  static Uint8List? presentedIdentity(int type, Uint8List body) =>
      preKeyRefs(type, body)?.identityKey;

  /// What a PreKey message names (its identity key and this device's
  /// prekeys it was built on), or null for another type or a malformed one.
  /// Nothing here is authenticated yet.
  static native.PreKeyMessageInfo? preKeyRefs(int type, Uint8List body) {
    if (type != prekeyType) return null;
    try {
      return signalCall(() => native.parsePreKeyMessage(ciphertext: body));
    } on SignalProtocolException {
      return null;
    }
  }

  /// Kept envelopes (`deferred_envelopes`) older than this (by local time of
  /// receipt) are given up, and retired prekeys are no longer kept for them.
  static const keptEnvelopeMaxAge = Duration(days: 30);

  /// This device's public identity key (for safety numbers).
  late final Uint8List identityPublicKey =
      signalCall(() => native.identityPublicKey(identityKeyPair: _identityKeyPair));

  /// The stored session record with [remoteName], for inspection in tests.
  Future<Uint8List?> rawSession(String remoteName) async {
    final rows = await _db.query('sessions',
        columns: ['record'], where: 'address = ?', whereArgs: [_addr(remoteName)]);
    return rows.isEmpty ? null : rows.first['record'] as Uint8List;
  }

  /// Runs [work] exclusively in one transaction, then [persist] in the same
  /// transaction. Protocol operations go through the [SignalUnit] passed to
  /// [work]; they throw [SignalProtocolException] for protocol failures and
  /// SQLite exceptions for storage failures. Any exception rolls back
  /// everything, including the protocol state written by earlier operations
  /// of the same unit.
  Future<T> unit<T>(
    Future<T> Function(SignalUnit u) work, {
    Future<void> Function(Transaction t, T result)? persist,
  }) {
    final done = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        final result = await _db.transaction((t) async {
          final value = await work(SignalUnit._(this, t));
          if (persist != null) await persist(t, value);
          return value;
        });
        done.complete(result);
      } on Object catch (e, st) {
        done.completeError(e, st);
      }
    });
    return done.future;
  }

  static String _addr(String name) => '$name.$addressDeviceId';

  // ---- key maintenance (replenishing and rotation, Ф-13)
  //
  // Order: keys are stored here (private records, advanced id counters and
  // the public part as the pending upload) in one transaction *before* they
  // are published, and the pending upload is cleared only after the server
  // confirmed it. So the server never hands out a key whose private part is
  // not stored here.

  static const _uuid = Uuid();

  static int _kvInt(Map<String, Uint8List> kv, String key) =>
      int.parse(String.fromCharCodes(kv[key]!));

  static Future<Map<String, Uint8List>> _kvRead(DatabaseExecutor ex) async => {
        for (final r in await ex.query('kv'))
          r['key'] as String: r['value'] as Uint8List,
      };

  static Future<void> _kvWrite(DatabaseExecutor ex, String key, Object? value) async {
    if (value == null) {
      await ex.delete('kv', where: 'key = ?', whereArgs: [key]);
      return;
    }
    await ex.insert(
        'kv',
        {
          'key': key,
          'value': Uint8List.fromList(utf8.encode(value.toString())),
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// The next free key ids (one-time EC, Kyber, signed).
  Future<({int prekey, int kyber, int signed})> nextKeyIds() async {
    final kv = await _kvRead(_db);
    return (
      prekey: _kvInt(kv, nextPrekeyIdKey),
      kyber: _kvInt(kv, nextKyberPrekeyIdKey),
      signed: _kvInt(kv, nextSignedPrekeyIdKey),
    );
  }

  /// When the signed and last-resort prekeys were last replaced; null for a
  /// database from before Ф-13 (then a rotation is due).
  Future<DateTime?> keysRotatedAt() async {
    final v = (await _kvRead(_db))[keysRotatedAtKey];
    return v == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(int.parse(String.fromCharCodes(v)));
  }

  /// The stored batch that still waits for `POST /v1/keys/publish`.
  Future<Map<String, dynamic>?> pendingKeyUpload() async {
    final v = (await _kvRead(_db))[pendingKeyUploadKey];
    return v == null ? null : jsonDecode(utf8.decode(v)) as Map<String, dynamic>;
  }

  /// Whether the next key publish must replace all one-time prekeys on the
  /// server (`replace_one_time: true`), set after re-importing into a new DB.
  Future<bool> needsOneTimePrekeyReplace() async =>
      (await _kvRead(_db)).containsKey(replaceOneTimePrekeysKey);

  /// Allocates [count] ids from [next], wrapping from [maxKeyId] to 1 and
  /// skipping [taken]. Returns the ids and the next free id after them.
  static (List<int>, int) allocateKeyIds(int next, int count, Set<int> taken) {
    final ids = <int>[];
    var id = next;
    var scanned = 0;
    while (ids.length < count) {
      if (id < 1 || id > maxKeyId) id = 1;
      if (!taken.contains(id)) ids.add(id);
      id++;
      if (++scanned > maxKeyId) throw StateError('no free key ids');
    }
    if (id > maxKeyId) id = 1;
    return (ids, id);
  }

  /// Consecutive runs of [ids] as (start, count), for the batch generators.
  static List<(int, int)> _runs(List<int> ids) {
    final out = <(int, int)>[];
    for (final id in ids) {
      if (out.isNotEmpty && out.last.$1 + out.last.$2 == id) {
        out[out.length - 1] = (out.last.$1, out.last.$2 + 1);
      } else {
        out.add((id, 1));
      }
    }
    return out;
  }

  static Future<Set<int>> _ids(DatabaseExecutor ex, String table) async => {
        for (final r in await ex.query(table, columns: ['id'])) r['id'] as int,
      };

  /// Generates [ecCount] one-time EC and [kemCount] one-time Kyber prekeys
  /// and, with [rotate], a new signed and last-resort Kyber prekey; stores
  /// them with the advanced id counters and the pending upload in one
  /// transaction. Returns the pending upload (the publish request body).
  ///
  /// Generation runs off the UI thread and outside the transaction; the
  /// transaction fails if the counters moved meanwhile (nothing is stored).
  Future<Map<String, dynamic>> prepareKeyUpload({
    required int ecCount,
    required int kemCount,
    required bool rotate,
    bool replaceOneTime = false,
    required DateTime now,
  }) async {
    final kv = await _kvRead(_db);
    final nextEc = _kvInt(kv, nextPrekeyIdKey);
    final nextKem = _kvInt(kv, nextKyberPrekeyIdKey);
    final nextSigned = _kvInt(kv, nextSignedPrekeyIdKey);
    final (ecIds, ecAfter) =
        allocateKeyIds(nextEc, ecCount, await _ids(_db, 'prekeys'));
    final (kemIds, kemAfter) = allocateKeyIds(
        nextKem, kemCount + (rotate ? 1 : 0), await _ids(_db, 'kyber_prekeys'));
    final (signedIds, signedAfter) = rotate
        ? allocateKeyIds(nextSigned, 1, await _ids(_db, 'signed_prekeys'))
        : (const <int>[], nextSigned);

    final ec = <native.GeneratedPreKey>[];
    for (final (start, count) in _runs(ecIds)) {
      ec.addAll(await signalCallAsync(
          () => native.generatePreKeys(startId: start, count: count)));
    }
    final oneTimeKem = rotate ? kemIds.sublist(0, kemCount) : kemIds;
    final kem = <native.GeneratedSignedPreKey>[];
    for (final (start, count) in _runs(oneTimeKem)) {
      kem.addAll(await signalCallAsync(() => native.generateKyberPreKeys(
          identityKeyPair: _identityKeyPair, startId: start, count: count)));
    }
    native.GeneratedSignedPreKey? signed, lastResort;
    if (rotate) {
      signed = signalCall(() => native.generateSignedPreKey(
            identityKeyPair: _identityKeyPair,
            id: signedIds.single,
            timestampMs: BigInt.from(now.millisecondsSinceEpoch),
          ));
      lastResort = signalCall(() => native.generateKyberPreKey(
          identityKeyPair: _identityKeyPair, id: kemIds.last));
    }

    Map<String, dynamic> pub(int id, String type, Uint8List key,
            [Uint8List? sig]) =>
        {
          'key_id': id,
          'key_type': type,
          'public_key': base64Encode(key),
          if (sig != null) 'signature': base64Encode(sig),
        };
    final upload = <String, dynamic>{
      'batch_id': _uuid.v4(),
      if (replaceOneTime) 'replace_one_time': true,
      if (signed != null)
        'signed_prekey':
            pub(signed.id, keyTypeEc, signed.publicKey, signed.signature),
      if (lastResort != null)
        'pq_last_resort_prekey': pub(lastResort.id, keyTypeKem,
            lastResort.publicKey, lastResort.signature),
      'one_time_prekeys': [
        for (final k in ec) pub(k.id, keyTypeEc, k.publicKey),
      ],
      'pq_one_time_prekeys': [
        for (final k in kem) pub(k.id, keyTypeKem, k.publicKey, k.signature),
      ],
    };

    await _db.transaction((t) async {
      final cur = await _kvRead(t);
      if (cur.containsKey(pendingKeyUploadKey) ||
          _kvInt(cur, nextPrekeyIdKey) != nextEc ||
          _kvInt(cur, nextKyberPrekeyIdKey) != nextKem ||
          _kvInt(cur, nextSignedPrekeyIdKey) != nextSigned) {
        throw StateError('key ids changed during generation');
      }
      for (final k in ec) {
        await t.insert('prekeys', {'id': k.id, 'record': k.record});
      }
      for (final k in kem) {
        await t.insert('kyber_prekeys',
            {'id': k.id, 'record': k.record, 'is_last_resort': 0});
      }
      if (rotate) {
        await t.insert('signed_prekeys', {'id': signed!.id, 'record': signed.record});
        await t.insert('kyber_prekeys',
            {'id': lastResort!.id, 'record': lastResort.record, 'is_last_resort': 1});
        await _kvWrite(t, keysRotatedAtKey, now.millisecondsSinceEpoch);
      }
      await _kvWrite(t, nextPrekeyIdKey, ecAfter);
      await _kvWrite(t, nextKyberPrekeyIdKey, kemAfter);
      await _kvWrite(t, nextSignedPrekeyIdKey, signedAfter);
      await _kvWrite(t, pendingKeyUploadKey, jsonEncode(upload));
    });
    return upload;
  }

  /// The server rejected [upload] as a whole (`prekey_limit`): keeps at most
  /// [maxEc] / [maxKem] of its one-time keys and stores the result as the
  /// pending upload under a new batch id. The private records of the dropped
  /// keys stay: an earlier attempt of the same batch that timed out on this
  /// side may still be applied by the server. They are never published again
  /// and cost only storage; the id counters stay.
  Future<Map<String, dynamic>> trimKeyUpload(Map<String, dynamic> upload,
      {required int maxEc, required int maxKem}) async {
    List<Map<String, dynamic>> list(String k) =>
        (upload[k] as List? ?? const []).cast<Map<String, dynamic>>();
    final ec = list('one_time_prekeys');
    final kem = list('pq_one_time_prekeys');
    final keepEc = ec.take(maxEc < 0 ? 0 : maxEc).toList();
    final keepKem = kem.take(maxKem < 0 ? 0 : maxKem).toList();
    final trimmed = {
      ...upload,
      'batch_id': _uuid.v4(),
      'one_time_prekeys': keepEc,
      'pq_one_time_prekeys': keepKem,
    };
    await _db.transaction(
        (t) => _kvWrite(t, pendingKeyUploadKey, jsonEncode(trimmed)));
    return trimmed;
  }

  /// The server accepted [upload]: clears the pending upload and, for a
  /// rotation, marks the replaced signed and last-resort prekeys as retired
  /// at [now] (they are deleted after the grace period).
  Future<void> finishKeyUpload(Map<String, dynamic> upload, DateTime now) =>
      _db.transaction((t) async {
        final ms = now.millisecondsSinceEpoch;
        final signed = upload['signed_prekey'] as Map<String, dynamic>?;
        if (signed != null) {
          await t.update('signed_prekeys', {'retired_at': ms},
              where: 'id != ? AND retired_at IS NULL',
              whereArgs: [signed['key_id']]);
        }
        final last = upload['pq_last_resort_prekey'] as Map<String, dynamic>?;
        if (last != null) {
          await t.update('kyber_prekeys', {'retired_at': ms},
              where: 'is_last_resort = 1 AND id != ? AND retired_at IS NULL',
              whereArgs: [last['key_id']]);
        }
        final cur = (await _kvRead(t))[pendingKeyUploadKey];
        if (cur != null &&
            (jsonDecode(utf8.decode(cur)) as Map)['batch_id'] == upload['batch_id']) {
          await _kvWrite(t, pendingKeyUploadKey, null);
        }
        if (upload['replace_one_time'] == true) {
          await _kvWrite(t, replaceOneTimePrekeysKey, null);
        }
      });

  /// The server keeps rejecting [upload]: forgets it without publishing. Its
  /// one-time keys stay stored (see [trimKeyUpload]); its signed and
  /// last-resort prekeys are retired at once, and the rotation is due again.
  Future<void> abandonKeyUpload(Map<String, dynamic> upload, DateTime now) =>
      _db.transaction((t) async {
        final ms = now.millisecondsSinceEpoch;
        final signed = upload['signed_prekey'] as Map<String, dynamic>?;
        if (signed != null) {
          await t.update('signed_prekeys', {'retired_at': ms},
              where: 'id = ?', whereArgs: [signed['key_id']]);
          await _kvWrite(t, keysRotatedAtKey, 0);
        }
        final last = upload['pq_last_resort_prekey'] as Map<String, dynamic>?;
        if (last != null) {
          await t.update('kyber_prekeys', {'retired_at': ms},
              where: 'id = ?', whereArgs: [last['key_id']]);
          await _kvWrite(t, keysRotatedAtKey, 0);
        }
        await _kvWrite(t, pendingKeyUploadKey, null);
      });

  /// Deletes signed and last-resort prekeys retired before [cutoff], with the
  /// used base keys of those last-resort prekeys. A prekey named by a PreKey
  /// message kept for the user's decision (`deferred_envelopes`, Ф-18) is
  /// kept while that envelope is younger than [keptEnvelopeMaxAge] ([now]:
  /// the current time), so it still opens, but only if it was retired less
  /// than [keptEnvelopeMaxAge] before [cutoff] (the grace period): nothing
  /// else is held back, and junk envelopes naming an old prekey cannot keep
  /// it forever.
  Future<void> deleteRetiredKeys(DateTime cutoff, {DateTime? now}) =>
      _db.transaction((t) async {
        final ms = cutoff.millisecondsSinceEpoch;
        final keptSince = (now ?? DateTime.now())
            .subtract(keptEnvelopeMaxAge)
            .millisecondsSinceEpoch;
        // The prekey ids of a kept envelope are not authenticated, so the
        // server could name any old prekey in fresh junk envelopes. A genuine
        // kept envelope (received at most keptEnvelopeMaxAge ago) names a
        // prekey that was current when it was sent, i.e. retired at most the
        // grace period before it arrived: older prekeys are never held.
        final heldSince =
            cutoff.subtract(keptEnvelopeMaxAge).millisecondsSinceEpoch;
        String notKept(String column) =>
            '(retired_at < $heldSince OR '
            'id NOT IN (SELECT $column FROM deferred_envelopes '
            'WHERE $column IS NOT NULL AND created_at >= $keptSince))';
        await t.delete('signed_prekeys',
            where: 'retired_at IS NOT NULL AND retired_at < ? AND '
                '${notKept('signed_prekey_id')}',
            whereArgs: [ms]);
        final kyber = [
          for (final r in await t.query('kyber_prekeys',
              columns: ['id'],
              where: 'retired_at IS NOT NULL AND retired_at < ? AND '
                  '${notKept('kyber_prekey_id')}',
              whereArgs: [ms]))
            r['id'] as int,
        ];
        for (final id in kyber) {
          await t.delete('kyber_used_base_keys',
              where: 'kyber_id = ?', whereArgs: [id]);
          await t.delete('kyber_prekeys', where: 'id = ?', whereArgs: [id]);
        }
      });

  /// The private record of a signed (or, with [kyber], Kyber) prekey.
  Future<Uint8List?> keyRecord(int id, {bool kyber = false}) async {
    final rows = await _db.query(kyber ? 'kyber_prekeys' : 'signed_prekeys',
        columns: ['record'], where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : rows.first['record'] as Uint8List;
  }

  // ---- snapshot and delta

  Future<StoreSnapshot> _snapshot(
    DatabaseExecutor ex, {
    String? remoteName,
    int? preKeyId,
    int? signedPreKeyId,
    int? kyberPreKeyId,
    (String, String)? senderKey,
  }) async {
    Future<Uint8List?> one(String table, String col, String where, List<Object> args) async {
      final rows = await ex.query(table, columns: [col], where: where, whereArgs: args);
      return rows.isEmpty ? null : rows.first[col] as Uint8List?;
    }

    Uint8List? session, remoteIdentity, expectedIdentity;
    if (remoteName != null) {
      final addr = _addr(remoteName);
      session = await one('sessions', 'record', 'address = ?', [addr]);
      remoteIdentity = await one('identities', 'key', 'address = ?', [addr]);
      if (remoteIdentity == null) {
        // Before the first session: for a contact only the key the user
        // trusts (`contacts.verified_key`: first seen or confirmed), never
        // the one the server reports now, so a key the server swapped opens
        // nothing before the user decides (Ф-18); never bypass contact key
        // verification via group_member_devices. For a non-contact group
        // member use the key from /state in `group_member_devices` (TOFU).
        final contact = await ex.query('contacts',
            columns: ['verified_key'],
            where: 'device_id = ?',
            whereArgs: [remoteName],
            limit: 1);
        expectedIdentity = contact.isEmpty
            ? null
            : contact.first['verified_key'] as Uint8List?;
        if (contact.isEmpty) {
          final rows = await ex.rawQuery(
              'SELECT g.identity_key FROM group_member_devices g '
              'LEFT JOIN contacts c ON c.user_id = g.user_id '
              'WHERE g.device_id = ? AND c.user_id IS NULL LIMIT 1',
              [remoteName]);
          if (rows.isNotEmpty) {
            expectedIdentity = rows.first['identity_key'] as Uint8List?;
          }
        }
      }
    }
    final preKey =
        preKeyId == null ? null : await one('prekeys', 'record', 'id = ?', [preKeyId]);
    final signedPreKey = signedPreKeyId == null
        ? null
        : await one('signed_prekeys', 'record', 'id = ?', [signedPreKeyId]);
    Uint8List? kyber;
    var lastResort = false;
    final usedBaseKeys = <Uint8List>[];
    if (kyberPreKeyId != null) {
      final rows = await ex.query('kyber_prekeys',
          columns: ['record', 'is_last_resort'],
          where: 'id = ?',
          whereArgs: [kyberPreKeyId]);
      if (rows.isNotEmpty) {
        kyber = rows.first['record'] as Uint8List;
        lastResort = (rows.first['is_last_resort'] as int) != 0;
      }
      if (lastResort) {
        for (final r in await ex.query('kyber_used_base_keys',
            columns: ['base_key'],
            where: 'kyber_id = ?',
            whereArgs: [kyberPreKeyId])) {
          usedBaseKeys.add(r['base_key'] as Uint8List);
        }
      }
    }
    final senderKeyRecord = senderKey == null
        ? null
        : await one('sender_keys', 'record', 'sender = ? AND distribution_id = ?',
            [senderKey.$1, senderKey.$2]);
    return StoreSnapshot(
      identityKeyPair: _identityKeyPair,
      registrationId: _registrationId,
      remoteName: remoteName,
      remoteDeviceId: addressDeviceId,
      session: session,
      remoteIdentity: remoteIdentity,
      expectedIdentity: expectedIdentity,
      preKeyId: preKey == null ? null : preKeyId,
      preKeyRecord: preKey,
      signedPreKeyId: signedPreKey == null ? null : signedPreKeyId,
      signedPreKeyRecord: signedPreKey,
      kyberPreKeyId: kyber == null ? null : kyberPreKeyId,
      kyberPreKeyRecord: kyber,
      kyberPreKeyIsLastResort: lastResort,
      kyberUsedBaseKeys: usedBaseKeys,
      senderKey: senderKeyRecord,
    );
  }

  Future<void> _applySenderKey(
      Transaction t, StoreDelta d, (String, String) senderKey) async {
    if (d.senderKey == null) return;
    await t.insert(
      'sender_keys',
      {'sender': senderKey.$1, 'distribution_id': senderKey.$2, 'record': d.senderKey!},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> _apply(Transaction t, StoreDelta d, String remoteName) async {
    final addr = _addr(remoteName);
    if (d.session != null) {
      await t.insert('sessions', {'address': addr, 'record': d.session!},
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    if (d.remoteIdentity != null) {
      await t.insert('identities', {'address': addr, 'key': d.remoteIdentity!},
          conflictAlgorithm: ConflictAlgorithm.replace);
    }
    if (d.removePreKeyId != null) {
      await t.delete('prekeys', where: 'id = ?', whereArgs: [d.removePreKeyId]);
    }
    if (d.removeKyberPreKeyId != null) {
      await t.delete('kyber_prekeys',
          where: 'id = ? AND is_last_resort = 0',
          whereArgs: [d.removeKyberPreKeyId]);
    }
    if (d.markKyberLastResortUsedId != null &&
        d.markKyberLastResortEcId != null &&
        d.markKyberLastResortBaseKey != null) {
      await t.insert(
        'kyber_used_base_keys',
        {
          'kyber_id': d.markKyberLastResortUsedId!,
          'ec_prekey_id': d.markKyberLastResortEcId!,
          'base_key': d.markKyberLastResortBaseKey!,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
  }
}

/// Protocol operations inside one [SignalStore.unit].
class SignalUnit {
  SignalUnit._(this._s, this.transaction);
  final SignalStore _s;

  /// The unit's transaction, for reads that must see its pending writes.
  final Transaction transaction;

  BigInt get _nowMs => BigInt.from(DateTime.now().millisecondsSinceEpoch);

  Future<bool> hasSession(String remoteName) async => (await transaction.query(
          'sessions',
          columns: ['address'],
          where: 'address = ?',
          whereArgs: [SignalStore._addr(remoteName)]))
      .isNotEmpty;

  /// Starts a PQXDH session with [remoteName] from its claimed key bundle.
  Future<void> processPreKeyBundle(
      String remoteName, native.PreKeyBundleInput bundle) async {
    final snap = await _s._snapshot(transaction, remoteName: remoteName);
    final delta = signalCall(() => native.processPreKeyBundleOp(
          localName: _s.localName,
          localDeviceId: SignalStore.addressDeviceId,
          remoteName: remoteName,
          remoteDeviceId: SignalStore.addressDeviceId,
          bundle: bundle,
          nowMs: _nowMs,
          snapshot: snap,
        ));
    await _s._apply(transaction, delta, remoteName);
  }

  Future<SignalCiphertext> encrypt(String remoteName, Uint8List plaintext) async {
    final snap = await _s._snapshot(transaction, remoteName: remoteName);
    final r = signalCall(() => native.encryptDirect(
          localName: _s.localName,
          localDeviceId: SignalStore.addressDeviceId,
          remoteName: remoteName,
          remoteDeviceId: SignalStore.addressDeviceId,
          plaintext: plaintext,
          nowMs: _nowMs,
          snapshot: snap,
        ));
    await _s._apply(transaction, r.delta, remoteName);
    return SignalCiphertext(r.messageType, r.ciphertext);
  }

  /// Decrypts a message of [type] from [remoteName]. An
  /// [UntrustedIdentityException] carries the key a PreKey message presented.
  Future<Uint8List> decrypt(String remoteName, int type, Uint8List body) async {
    native.PreKeyMessageInfo? info;
    if (type == SignalStore.prekeyType) {
      info = signalCall(() => native.parsePreKeyMessage(ciphertext: body));
    }
    final snap = await _s._snapshot(
      transaction,
      remoteName: remoteName,
      preKeyId: info?.preKeyId,
      signedPreKeyId: info?.signedPreKeyId,
      kyberPreKeyId: info?.kyberPreKeyId,
    );
    final native.DecryptResult r;
    try {
      r = signalCall(() => native.decryptDirect(
            localName: _s.localName,
            localDeviceId: SignalStore.addressDeviceId,
            remoteName: remoteName,
            remoteDeviceId: SignalStore.addressDeviceId,
            messageType: type,
            ciphertext: body,
            snapshot: snap,
          ));
    } on UntrustedIdentityException catch (e) {
      throw e.withIdentityKey(info?.identityKey);
    }
    await _s._apply(transaction, r.delta, remoteName);
    return r.plaintext;
  }

  // ---- sender keys (groups, Ф-11/Ф-12; not used by Messenger yet)

  /// Creates (or reuses) this device's sender key for [distributionId] and
  /// returns the distribution message to send over 1:1 sessions.
  Future<Uint8List> createSenderKeyDistribution(String distributionId) async {
    final key = (SignalStore._addr(_s.localName), distributionId);
    final snap = await _s._snapshot(transaction, senderKey: key);
    final r = signalCall(() => native.createSenderKeyDistribution(
          senderName: _s.localName,
          senderDeviceId: SignalStore.addressDeviceId,
          distributionId: distributionId,
          snapshot: snap,
        ));
    await _s._applySenderKey(transaction, r.delta, key);
    return r.message;
  }

  Future<void> processSenderKeyDistribution(
      String senderName, String distributionId, Uint8List message) async {
    final key = (SignalStore._addr(senderName), distributionId);
    final snap = await _s._snapshot(transaction, senderKey: key);
    final delta = signalCall(() => native.processSenderKeyDistribution(
          senderName: senderName,
          senderDeviceId: SignalStore.addressDeviceId,
          distributionId: distributionId,
          message: message,
          snapshot: snap,
        ));
    await _s._applySenderKey(transaction, delta, key);
  }

  Future<Uint8List> encryptGroup(String distributionId, Uint8List plaintext) async {
    final key = (SignalStore._addr(_s.localName), distributionId);
    final snap = await _s._snapshot(transaction, senderKey: key);
    final r = signalCall(() => native.encryptGroup(
          senderName: _s.localName,
          senderDeviceId: SignalStore.addressDeviceId,
          distributionId: distributionId,
          plaintext: plaintext,
          snapshot: snap,
        ));
    await _s._applySenderKey(transaction, r.delta, key);
    return r.ciphertext;
  }

  Future<Uint8List> decryptGroup(
      String senderName, String distributionId, Uint8List ciphertext) async {
    final key = (SignalStore._addr(senderName), distributionId);
    final snap = await _s._snapshot(transaction, senderKey: key);
    final r = signalCall(() => native.decryptGroup(
          senderName: senderName,
          senderDeviceId: SignalStore.addressDeviceId,
          distributionId: distributionId,
          ciphertext: ciphertext,
          snapshot: snap,
        ));
    await _s._applySenderKey(transaction, r.delta, key);
    return r.plaintext;
  }
}
