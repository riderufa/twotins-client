import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/native/api/signal.dart' as native;
import 'package:messenger/crypto/prekey_maintainer.dart';
import 'package:messenger/crypto/signal_errors.dart';

import 'support/key_server.dart';
import 'support/signal_party.dart';

/// Rotation of the signed and last-resort Kyber prekeys (Ф-13) with real
/// libsignal sessions: PreKey messages built on a bundle claimed before the
/// rotation still decrypt within the grace period; new sessions use the new
/// keys.
void main() {
  late Directory tmp;
  late Party alice, bob, carol;
  late FakeKeyServer server;
  late PrekeyMaintainer bobKeys;
  late DateTime start, now;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('prekey_rotation_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    carol = Party('carol', 'dev-carol', tmp.path);
    for (final p in [alice, bob, carol]) {
      await p.init();
    }
    for (final (a, b) in [(alice, bob), (carol, bob)]) {
      await a.addContact(b);
      await b.addContact(a);
    }
    server = FakeKeyServer(bob.keys);
    start = now = DateTime.now();
    bobKeys = PrekeyMaintainer(
      api: server.api(userId: bob.userId, deviceId: bob.deviceId),
      store: bob.store,
      keys: DeviceKeyStore(bob.kv, bob.userId),
      clock: () => now,
    );
  });

  tearDown(() async {
    for (final p in [alice, bob, carol]) {
      await p.close();
    }
    await tmp.delete(recursive: true);
  });

  Future<void> rotateAt(Duration after) async {
    now = start.add(after);
    final before = server.signed['key_id'];
    await bobKeys.refresh();
    expect(bobKeys.lastError, isNull);
    expect(server.signed['key_id'], isNot(before));
  }

  native.PreKeyMessageInfo info(Uint8List envelope) =>
      native.parsePreKeyMessage(ciphertext: Uint8List.sublistView(envelope, 1));

  test('a PreKey message on the old signed and last-resort keys decrypts '
      'within the grace period', () async {
    // Claimed before the rotation: one with a one-time Kyber prekey, one
    // with the last-resort Kyber prekey.
    final fromAlice = await alice.encryptFor(bob, 'до смены', bundle: server.claim());
    final fromCarol =
        await carol.encryptFor(bob, 'на last-resort', bundle: server.claim(lastResort: true));
    expect(info(fromAlice).signedPreKeyId, 1);
    expect(info(fromCarol).kyberPreKeyId, DeviceKeyStore.kyberLastResortId);

    await rotateAt(const Duration(days: 8));
    expect(server.signed['key_id'], 2);

    // Delivered 20 days after the rotation.
    now = start.add(const Duration(days: 28));
    await bobKeys.refresh();
    expect(await bob.decryptFrom(alice, fromAlice), 'до смены');
    expect(await bob.decryptFrom(carol, fromCarol), 'на last-resort');
    // The sessions continue normally.
    expect(await alice.decryptFrom(bob, await bob.encryptFor(alice, 'ок')), 'ок');
    expect(await carol.decryptFrom(bob, await bob.encryptFor(carol, 'ок')), 'ок');
  });

  test('a new session after the rotation uses the new keys', () async {
    await rotateAt(const Duration(days: 8));
    final bundle = server.claim(lastResort: true);
    final first = await carol.encryptFor(bob, 'привет', bundle: bundle);
    expect(info(first).signedPreKeyId, 2);
    expect(info(first).kyberPreKeyId, server.lastResort['key_id']);
    expect(info(first).kyberPreKeyId, isNot(DeviceKeyStore.kyberLastResortId));
    expect(await bob.decryptFrom(carol, first), 'привет');
    expect(await carol.decryptFrom(bob, await bob.encryptFor(carol, 'и тебе')), 'и тебе');
    // A one-time Kyber prekey with the new signed prekey works too.
    final second = await alice.encryptFor(bob, 'hi', bundle: server.claim());
    expect(info(second).signedPreKeyId, 2);
    expect(await bob.decryptFrom(alice, second), 'hi');
  });

  test('after the grace period the old signed prekey is gone', () async {
    final stale = await alice.encryptFor(bob, 'слишком поздно', bundle: server.claim());
    await rotateAt(const Duration(days: 8));
    await rotateAt(const Duration(days: 8 + 31)); // cleanup runs first
    expect(
        (await bob.db.db.query('signed_prekeys', where: 'id = 1')), isEmpty);
    await expectLater(
        bob.decryptFrom(alice, stale), throwsA(isA<SignalProtocolException>()));
  });
}
