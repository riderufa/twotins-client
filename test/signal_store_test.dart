import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/native/api/signal.dart' as native;
import 'package:messenger/crypto/native/store.dart';
import 'package:messenger/crypto/signal_errors.dart';
import 'package:messenger/crypto/signal_store.dart';
import 'package:uuid/uuid.dart';

import 'support/signal_party.dart';

void main() {
  late Directory tmp;
  late Party alice, bob;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('signal_store_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    await alice.init();
    await bob.init();
    await alice.addContact(bob);
    await bob.addContact(alice);
  });

  tearDown(() async {
    await alice.close();
    await bob.close();
    await tmp.delete(recursive: true);
  });

  Future<int> count(Party p, String table, [String? where, List<Object>? args]) async =>
      (await p.db.db.query(table, where: where, whereArgs: args)).length;

  test('conversation survives closing and reopening both databases', () async {
    final first = await alice.encryptFor(bob, 'привет');
    expect(first[0], SignalStore.prekeyType);
    expect(await bob.decryptFrom(alice, first), 'привет');

    // The used one-time EC and Kyber prekeys are deleted, and the private
    // copies in secure storage were dropped when the database took the keys.
    expect(await count(bob, 'prekeys', 'id = ?', [bob.keys.prekeys.first.id]), 0);
    expect(await count(bob, 'kyber_prekeys', 'id = ?', [bob.keys.kyberPrekeys.first.id]), 0);
    expect(await count(bob, 'kyber_prekeys', 'is_last_resort = 1'), 1);
    final active = (await DeviceKeyStore(bob.kv, bob.userId).active())!;
    expect(active.prekeys, isEmpty);
    expect(active.kyberPrekeys, isEmpty);

    await alice.close();
    await bob.close();
    await alice.open();
    await bob.open();

    final reply = await bob.encryptFor(alice, 'и тебе');
    expect(reply[0], SignalStore.whisperType);
    expect(await alice.decryptFrom(bob, reply), 'и тебе');
    for (var i = 0; i < 5; i++) {
      expect(await bob.decryptFrom(alice, await alice.encryptFor(bob, '$i')), '$i');
    }
  });

  test('key id counters for replenishing are kept in kv', () async {
    Future<int> kv(String key) async => int.parse(String.fromCharCodes(
        (await bob.db.db.query('kv', where: 'key = ?', whereArgs: [key]))
            .single['value'] as Uint8List));
    expect(await kv(SignalStore.nextPrekeyIdKey), 101);
    expect(await kv(SignalStore.nextKyberPrekeyIdKey), 102);
    expect(await kv(SignalStore.nextSignedPrekeyIdKey), 2);
    expect(await count(bob, 'prekeys'), 100);
    expect(await count(bob, 'kyber_prekeys'), 101);
  });

  test('a session after PQXDH has the SPQR (post-quantum) ratchet on both sides',
      () async {
    await bob.decryptFrom(alice, await alice.encryptFor(bob, 'pq'));
    final aliceSide = (await alice.store.rawSession(bob.deviceId))!;
    final bobSide = (await bob.store.rawSession(alice.deviceId))!;
    expect(native.hasSpqrRatchet(sessionBytes: aliceSide), isTrue);
    expect(native.hasSpqrRatchet(sessionBytes: bobSide), isTrue);
  });

  test('a failed transaction leaves no protocol state behind', () async {
    await expectLater(
      alice.store.unit((u) async {
        await u.processPreKeyBundle(bob.deviceId, bob.bundle());
        return 1;
      }, persist: (t, _) async => throw StateError('disk full')),
      throwsStateError,
    );
    expect(await alice.store.hasSession(bob.deviceId), isFalse);

    // A decrypt whose message row cannot be saved must not consume the
    // prekeys or create a session: the envelope stays un-ACKed and retries.
    final ct = await alice.encryptFor(bob, 'x');
    await expectLater(
      bob.store.unit((u) async {
        await u.decrypt(alice.deviceId, ct[0], Uint8List.sublistView(ct, 1));
        return 1;
      }, persist: (t, _) async => throw StateError('disk full')),
      throwsStateError,
    );
    expect(await bob.store.hasSession(alice.deviceId), isFalse);
    expect(await count(bob, 'prekeys'), 100);
    expect(await count(bob, 'kyber_prekeys'), 101);
    expect(await count(bob, 'identities'), 0);
    expect(await bob.decryptFrom(alice, ct), 'x');
  });

  test('rollback after decrypt keeps the ratchet; the same message decrypts again',
      () async {
    await bob.decryptFrom(alice, await alice.encryptFor(bob, 'hello'));
    final reply = await bob.encryptFor(alice, 'reply');
    await alice.decryptFrom(bob, reply);
    final ct = await alice.encryptFor(bob, 'must survive rollback');
    expect(ct[0], SignalStore.whisperType);
    final before = await bob.store.rawSession(alice.deviceId);

    await expectLater(
      bob.store.unit((u) async {
        final plain =
            await u.decrypt(alice.deviceId, ct[0], Uint8List.sublistView(ct, 1));
        return utf8.decode(plain);
      }, persist: (t, body) async {
        await t.insert('seen_envelopes', {'envelope_id': 'e1'});
        throw StateError('crash before commit');
      }),
      throwsStateError,
    );
    expect(await bob.store.rawSession(alice.deviceId), before);
    expect(await count(bob, 'seen_envelopes'), 0);

    expect(await bob.decryptFrom(alice, ct), 'must survive rollback');
    expect(await bob.store.rawSession(alice.deviceId), isNot(before));
    // The committed message cannot be decrypted twice.
    await expectLater(
        bob.decryptFrom(alice, ct), throwsA(isA<DuplicateMessageException>()));
  });

  test('a snapshot loaded for another address fails with AddressMismatch',
      () async {
    final kp = alice.keys.identityKeyPair;
    StoreSnapshot snapshotFor(String remote) => StoreSnapshot(
          identityKeyPair: kp,
          registrationId: alice.keys.registrationId,
          remoteName: remote,
          remoteDeviceId: 1,
          expectedIdentity: bob.keys.identityPublicKey,
          kyberPreKeyIsLastResort: false,
          kyberUsedBaseKeys: const [],
        );
    expect(
      () => signalCall(() => native.processPreKeyBundleOp(
            localName: alice.deviceId,
            localDeviceId: 1,
            remoteName: bob.deviceId,
            remoteDeviceId: 1,
            bundle: bob.bundle(),
            nowMs: BigInt.from(DateTime.now().millisecondsSinceEpoch),
            snapshot: snapshotFor('dev-mallory'),
          )),
      throwsA(isA<AddressMismatchException>()),
    );
    expect(
      () => signalCall(() => native.encryptDirect(
            localName: alice.deviceId,
            localDeviceId: 1,
            remoteName: bob.deviceId,
            remoteDeviceId: 1,
            plaintext: Uint8List.fromList([1]),
            nowMs: BigInt.from(DateTime.now().millisecondsSinceEpoch),
            snapshot: snapshotFor('dev-mallory'),
          )),
      throwsA(isA<AddressMismatchException>()),
    );
    // The same call with the right address goes through.
    final delta = signalCall(() => native.processPreKeyBundleOp(
          localName: alice.deviceId,
          localDeviceId: 1,
          remoteName: bob.deviceId,
          remoteDeviceId: 1,
          bundle: bob.bundle(),
          nowMs: BigInt.from(DateTime.now().millisecondsSinceEpoch),
          snapshot: snapshotFor(bob.deviceId),
        ));
    expect(delta.session, isNotNull);
  });

  test('an identity key is trusted only if it matches the contact key', () async {
    final mallory = Party('mallory', 'dev-mallory', tmp.path);
    await mallory.init();
    addTearDown(mallory.close);

    // Sending: no contact row for the device → untrusted.
    await expectLater(
      alice.store.unit((u) => u.processPreKeyBundle(mallory.deviceId, mallory.bundle())),
      throwsA(isA<UntrustedIdentityException>()),
    );
    // Sending: the bundle's key differs from the contact's key → untrusted.
    await alice.addContact(mallory, identityKey: bob.keys.identityPublicKey);
    await expectLater(
      alice.store.unit((u) => u.processPreKeyBundle(mallory.deviceId, mallory.bundle())),
      throwsA(isA<UntrustedIdentityException>()),
    );
    expect(await alice.store.hasSession(mallory.deviceId), isFalse);

    // Receiving: a PreKey message from a key other than the contact's is
    // rejected and the exception carries the presented key.
    await mallory.addContact(alice);
    final ct = await mallory.encryptFor(alice, 'trust me');
    final err = await alice
        .decryptFrom(mallory, ct)
        .then<Object?>((_) => null, onError: (Object e) => e);
    expect(err, isA<UntrustedIdentityException>());
    expect((err as UntrustedIdentityException).identityKey,
        mallory.keys.identityPublicKey);
    expect(await alice.store.hasSession(mallory.deviceId), isFalse);
    expect(await count(alice, 'identities'), 0);
  });

  test('last-resort Kyber prekey: a replayed PreKey message (same base key) is rejected',
      () async {
    final bundle = bob.bundle(oneTime: false, lastResort: true);
    expect(bundle.kyberPreKeyId, DeviceKeyStore.kyberLastResortId);
    final ct = await alice.encryptFor(bob, 'first', bundle: bundle);
    expect(await bob.decryptFrom(alice, ct), 'first');
    // The last-resort key stays; its use with this base key is recorded.
    expect(await count(bob, 'kyber_prekeys', 'id = ?', [DeviceKeyStore.kyberLastResortId]), 1);
    expect(await count(bob, 'kyber_used_base_keys'), 1);

    // Without the session (e.g. it was reset), the same message must not
    // start a new one.
    await bob.db.db.delete('sessions');
    await expectLater(bob.decryptFrom(alice, ct), throwsA(isA<InvalidMessageException>()));
    expect(await bob.store.hasSession(alice.deviceId), isFalse);

    // A new session with the same last-resort key and a fresh base key works.
    await alice.db.db.delete('sessions');
    final again = await alice.encryptFor(bob, 'second',
        bundle: bob.bundle(oneTime: false, lastResort: true));
    expect(await bob.decryptFrom(alice, again), 'second');
    expect(await count(bob, 'kyber_used_base_keys'), 2);
  });

  test('a message for a prekey this device does not have is InvalidKeyId',
      () async {
    final ct = await alice.encryptFor(bob, 'x');
    final bundleUsed = bob.keys.kyberPrekeys.first.id;
    await bob.db.db.delete('kyber_prekeys', where: 'id = ?', whereArgs: [bundleUsed]);
    await expectLater(bob.decryptFrom(alice, ct), throwsA(isA<InvalidKeyIdException>()));
    await expectLater(
      bob.store.unit((u) => u.encrypt('dev-nobody', Uint8List.fromList([1]))),
      throwsA(isA<SessionNotFoundException>()),
    );
  });

  test('sender keys distributed over PQXDH sessions (wrapper only, groups later)',
      () async {
    final charlie = Party('charlie', 'dev-charlie', tmp.path);
    await charlie.init();
    addTearDown(charlie.close);
    await alice.addContact(charlie);
    await charlie.addContact(alice);
    final dist = const Uuid().v4();

    final skdm =
        await alice.store.unit((u) => u.createSenderKeyDistribution(dist));
    for (final p in [bob, charlie]) {
      final ct = await alice.store.unit((u) async {
        if (!await u.hasSession(p.deviceId)) {
          await u.processPreKeyBundle(p.deviceId, p.bundle());
        }
        return (await u.encrypt(p.deviceId, skdm)).toEnvelope();
      });
      await p.store.unit((u) async {
        final m = await u.decrypt(alice.deviceId, ct[0], Uint8List.sublistView(ct, 1));
        await u.processSenderKeyDistribution(alice.deviceId, dist, m);
      });
    }
    final groupCt = await alice.store.unit(
        (u) => u.encryptGroup(dist, Uint8List.fromList(utf8.encode('всем привет'))));
    for (final p in [bob, charlie]) {
      final plain =
          await p.store.unit((u) => u.decryptGroup(alice.deviceId, dist, groupCt));
      expect(utf8.decode(plain), 'всем привет');
    }
  });

  test('accepting a new key drops a stale stored identity and its session',
      () async {
    await bob.decryptFrom(alice, await alice.encryptFor(bob, 'hi'));
    await bob.store.acceptIdentity(alice.deviceId, alice.keys.identityPublicKey);
    expect(await bob.store.hasSession(alice.deviceId), isTrue);
    expect(await count(bob, 'identities'), 1);

    await bob.store.acceptIdentity(alice.deviceId, bob.keys.identityPublicKey);
    expect(await bob.store.hasSession(alice.deviceId), isFalse);
    expect(await count(bob, 'identities'), 0);
  });

  test('device keys of an older build are discarded instead of crashing', () async {
    final kv = bob.kv;
    final key = DeviceKeyStore.activeKeyFor(bob.userId);
    await kv.write(key,
        jsonEncode({'registration_id': 1, 'identity': 'AAAA', 'prekeys': []}));
    expect(await DeviceKeyStore(kv, bob.userId).active(), isNull);
    expect(await kv.read(key), isNull);
  });

  test('invite codes', () {
    const t = 'dbw5espjr74rw5mjv6zz55edlhelmaim';
    expect(InviteCode.parse(InviteCode.encode(t)), t);
    expect(InviteCode.parse('Добавь меня: msgr:$t спасибо'), t);
    expect(InviteCode.parse('  $t '), t);
    expect(InviteCode.parse('hello'), isNull);
  });
}
