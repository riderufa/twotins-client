import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/prekey_maintainer.dart';
import 'package:messenger/crypto/signal_store.dart';

import 'support/key_server.dart';
import 'support/signal_party.dart';

/// Replenishing and rotation (Ф-13) against a fake key server, with real
/// libsignal key generation.
void main() {
  late Directory tmp;
  late Party bob;
  late FakeKeyServer server;
  late ApiClient api;
  late DateTime now;

  PrekeyMaintainer maintainer({PrekeyPolicy policy = const PrekeyPolicy()}) =>
      PrekeyMaintainer(
        api: api,
        store: bob.store,
        keys: DeviceKeyStore(bob.kv, bob.userId),
        policy: policy,
        clock: () => now,
      );

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('prekey_maintainer_test');
    bob = Party('bob', 'dev-bob', tmp.path);
    await bob.init();
    server = FakeKeyServer(bob.keys);
    api = server.api(userId: bob.userId, deviceId: bob.deviceId);
    now = DateTime.now();
  });

  tearDown(() async {
    await bob.close();
    await tmp.delete(recursive: true);
  });

  Future<Set<int>> ids(String table, [String? where]) async => {
        for (final r in await bob.db.db.query(table, columns: ['id'], where: where))
          r['id'] as int,
      };
  List<int> keyIds(Map<String, dynamic> body, String field) => [
        for (final k in (body[field] as List).cast<Map<String, dynamic>>())
          k['key_id'] as int,
      ];

  test('replenishes below the threshold up to the target', () async {
    server.drain(85); // 15 of each kind left
    final m = maintainer();
    await m.refresh();
    expect(m.lastError, isNull);
    expect(server.publishes, hasLength(1));
    final p = server.publishes.single;
    expect(keyIds(p, 'one_time_prekeys'), [for (var i = 101; i <= 185; i++) i]);
    expect(keyIds(p, 'pq_one_time_prekeys'), [for (var i = 102; i <= 186; i++) i]);
    expect(p['signed_prekey'], isNull); // no rotation due yet
    expect(server.counts, {'one_time_prekeys': 100, 'pq_one_time_prekeys': 100});
    // The private parts are stored, the pending upload is cleared.
    expect((await ids('prekeys')).containsAll([101, 185]), isTrue);
    expect((await ids('kyber_prekeys')).containsAll([102, 186]), isTrue);
    expect(await bob.store.pendingKeyUpload(), isNull);
  });

  test('does nothing above the threshold', () async {
    server.drain(80); // exactly 20 left: not below the threshold
    await maintainer().refresh();
    expect(server.countRequests, 1);
    expect(server.publishes, isEmpty);
    expect(await bob.store.nextKeyIds(), (prekey: 101, kyber: 102, signed: 2));
  });

  test('one kind below the threshold tops up both', () async {
    server.ec.removeWhere((id, _) => id > 10); // 10 EC, 100 Kyber left
    await maintainer().refresh();
    final p = server.publishes.single;
    expect(keyIds(p, 'one_time_prekeys'), hasLength(90));
    expect(keyIds(p, 'pq_one_time_prekeys'), isEmpty);
  });

  test('a batch stored before a crash is published again, no new keys', () async {
    server.drain(90);
    server.failPublish.add('network');
    await maintainer().refresh();
    expect(server.ec, hasLength(10)); // nothing arrived
    final pending = (await bob.store.pendingKeyUpload())!;
    final next = await bob.store.nextKeyIds();
    final stored = (await ids('prekeys')).length;

    // The app is closed and started again.
    await bob.close();
    await bob.open();
    await maintainer().refresh();
    expect(server.publishes, hasLength(1));
    expect(server.publishes.single['batch_id'], pending['batch_id']);
    expect(keyIds(server.publishes.single, 'one_time_prekeys'),
        keyIds(pending, 'one_time_prekeys'));
    expect(await bob.store.nextKeyIds(), next);
    expect((await ids('prekeys')).length, stored);
    expect(await bob.store.pendingKeyUpload(), isNull);
    expect(server.counts['one_time_prekeys'], 100);
  });

  test('a lost response is retried with the same batch: claimed keys stay gone',
      () async {
    server.drain(90);
    server.failPublish.add('lost');
    await maintainer().refresh();
    final pending = (await bob.store.pendingKeyUpload())!;
    expect(server.ec, hasLength(100)); // applied, but the client does not know
    server.drain(5); // claimed meanwhile
    await maintainer().refresh();
    expect(server.publishes.map((p) => p['batch_id']),
        [pending['batch_id'], pending['batch_id']]);
    expect(server.ec, hasLength(95)); // the claimed ones were not re-inserted
    expect(await bob.store.pendingKeyUpload(), isNull);
  });

  test('id counters grow and survive a restart', () async {
    server.drain(90);
    await maintainer().refresh();
    expect(await bob.store.nextKeyIds(), (prekey: 191, kyber: 192, signed: 2));
    await bob.close();
    await bob.open();
    expect(await bob.store.nextKeyIds(), (prekey: 191, kyber: 192, signed: 2));
    server.drain(90);
    await maintainer().refresh();
    expect(keyIds(server.publishes.last, 'one_time_prekeys').first, 191);
    expect(keyIds(server.publishes.last, 'pq_one_time_prekeys').first, 192);
    expect(await bob.store.nextKeyIds(), (prekey: 281, kyber: 282, signed: 2));
    // Secure storage got the same high-water marks before publishing.
    final active = (await DeviceKeyStore(bob.kv, bob.userId).active())!;
    expect((active.nextPrekeyId, active.nextKyberPrekeyId), (281, 282));
  });

  test('key ids wrap after 0xFFFFFF and skip ids in use', () {
    void check((List<int>, int) got, List<int> ids, int next) {
      expect(got.$1, ids);
      expect(got.$2, next);
    }

    check(SignalStore.allocateKeyIds(0xFFFFFE, 5, {1, 2}),
        [0xFFFFFE, 0xFFFFFF, 3, 4, 5], 6);
    check(SignalStore.allocateKeyIds(0xFFFFFF, 1, {}), [0xFFFFFF], 1);
    check(SignalStore.allocateKeyIds(7, 0, {}), [], 7);
    expect(() => SignalStore.allocateKeyIds(1, 2, {for (var i = 1; i <= 0xFFFFFF; i++) i}),
        throwsStateError);
  });

  test('replenishing across the wrap-around uses free ids only', () async {
    await bob.db.db.update('kv', {'value': Uint8List.fromList('${0xFFFFFE}'.codeUnits)},
        where: 'key = ?', whereArgs: [SignalStore.nextPrekeyIdKey]);
    server.drain(97);
    // 1..90 were used; 91..100 were claimed but their messages are still on
    // the way, so their private parts are still stored.
    await bob.db.db.delete('prekeys', where: 'id <= 90');
    await maintainer().refresh();
    final published = keyIds(server.publishes.single, 'one_time_prekeys');
    expect(published, hasLength(97));
    expect(published.take(3), [0xFFFFFE, 0xFFFFFF, 1]);
    expect(published.where((id) => id > 90 && id <= 100), isEmpty);
    expect(published.last, 105); // 2 + 90 + 5
    expect((await bob.store.nextKeyIds()).prekey, 106);
  });

  test('signed and last-resort prekeys rotate by period, old ones live out the grace',
      () async {
    final start = now;
    var m = maintainer();
    await m.refresh();
    expect(server.publishes, isEmpty); // just registered

    now = start.add(const Duration(days: 8));
    await m.refresh();
    final rot = server.publishes.single;
    expect(rot['signed_prekey']['key_id'], 2);
    expect(rot['pq_last_resort_prekey']['key_id'], 102);
    expect(server.signed['key_id'], 2);
    expect(await ids('signed_prekeys', 'retired_at IS NULL'), {2});
    expect(await ids('signed_prekeys', 'retired_at IS NOT NULL'), {1});
    expect(await ids('kyber_prekeys', 'is_last_resort = 1 AND retired_at IS NULL'), {102});
    expect(await ids('kyber_prekeys', 'is_last_resort = 1 AND retired_at IS NOT NULL'), {101});
    // Secure storage: the new keys are current, the old ones kept as previous.
    final active = (await DeviceKeyStore(bob.kv, bob.userId).active())!;
    expect(active.signedPrekey.id, 2);
    expect(active.previousSignedPrekey!.id, 1);
    expect(active.kyberLastResort.id, 102);
    expect(active.previousKyberLastResort!.id, 101);
    await bob.db.db.insert('kyber_used_base_keys',
        {'kyber_id': 101, 'ec_prekey_id': 1, 'base_key': Uint8List(33)});

    // Not due again within the period.
    now = start.add(const Duration(days: 14));
    await m.refresh();
    expect(server.publishes, hasLength(1));

    // 29 days after the rotation the old keys are still there.
    now = start.add(const Duration(days: 8 + 29));
    m = maintainer();
    await m.refresh();
    expect(server.publishes, hasLength(2)); // the next rotation: 3 / 103
    expect(await ids('signed_prekeys'), {1, 2, 3});
    expect((await ids('kyber_prekeys', 'is_last_resort = 1')), {101, 102, 103});

    // 31 days after: deleted, with the used base keys of the last-resort key.
    now = start.add(const Duration(days: 8 + 31));
    await m.refresh();
    expect(await ids('signed_prekeys'), {2, 3});
    expect(await ids('kyber_prekeys', 'is_last_resort = 1'), {102, 103});
    expect(await bob.db.db.query('kyber_used_base_keys'), isEmpty);
  });

  test('a call during a run makes the run repeat', () async {
    final firstStarted = Completer<void>();
    final gate = Completer<void>();
    var calls = 0;
    server.onCount = () async {
      if (++calls == 1) {
        firstStarted.complete();
        await gate.future;
      }
    };
    final m = maintainer();
    final first = m.refresh();
    await firstStarted.future;
    expect(server.countRequests, 1);
    server.drain(90); // keys were claimed while the first run was busy
    final second = m.refresh();
    final third = m.refresh();
    gate.complete();
    await Future.wait([first, second, third]);
    expect(server.countRequests, 2); // two calls during the run: one repeat
    expect(server.publishes, hasLength(1));
    expect(server.counts['one_time_prekeys'], 100);
    // Idle again: a new call starts a new run.
    await m.refresh();
    expect(server.countRequests, 3);
  });

  test('prekey_limit: the batch is trimmed to the room left',
      () async {
    server.drain(90);
    // The count says 10, but meanwhile the server got 430 more keys of each
    // kind (e.g. a publish from an earlier run), so 90 do not fit.
    server.countOverrides.add({'one_time_prekeys': 10, 'pq_one_time_prekeys': 10});
    for (var i = 0; i < 430; i++) {
      server.ec[10000 + i] = server.ec.values.first;
      server.kem[10000 + i] = server.kem.values.first;
    }
    final m = maintainer();
    await m.refresh();
    expect(m.lastError, isNull);
    expect(server.publishes, hasLength(2));
    final full = keyIds(server.publishes[0], 'one_time_prekeys');
    final trimmed = keyIds(server.publishes[1], 'one_time_prekeys');
    expect(full, hasLength(90));
    expect(trimmed, full.take(60).toList()); // 500 - 440
    expect(server.publishes[1]['batch_id'], isNot(server.publishes[0]['batch_id']));
    expect(server.counts, {'one_time_prekeys': 500, 'pq_one_time_prekeys': 500});
    // Dropped keys keep their private part (a timed-out earlier attempt of
    // the batch could still land on the server); they are never re-sent.
    expect((await ids('prekeys')).containsAll(full), isTrue);
    expect(await bob.store.pendingKeyUpload(), isNull);
  });

  test('prekey_limit with a lower server limit: one-time keys are dropped, '
      'the rotation still goes out', () async {
    server.limit = 50;
    server.drain(90); // 10 left; the server takes at most 50
    now = now.add(const Duration(days: 8));
    final m = maintainer();
    await m.refresh();
    expect(m.lastError, isNull);
    expect(server.publishes, hasLength(3));
    expect(keyIds(server.publishes[2], 'one_time_prekeys'), isEmpty);
    expect(server.signed['key_id'], 2);
    expect(server.counts['one_time_prekeys'], 10);
    expect((await bob.store.keysRotatedAt())!.millisecondsSinceEpoch,
        now.millisecondsSinceEpoch);
    expect(await bob.store.pendingKeyUpload(), isNull);
  });

  test('a batch the server keeps rejecting is abandoned; the rotation is retried',
      () async {
    server.limit = 5; // below the 10 still stored: every publish is rejected
    server.drain(90);
    now = now.add(const Duration(days: 8));
    final m = maintainer();
    await m.refresh();
    expect((m.lastError as ApiException).code, 'prekey_limit');
    expect(server.publishes, hasLength(3));
    expect(server.signed['key_id'], 1);
    expect(await bob.store.pendingKeyUpload(), isNull);
    expect(await ids('signed_prekeys', 'retired_at IS NULL'), {1});
    // The limit is fixed on the server: the next run rotates again.
    server.limit = 500;
    await m.refresh();
    expect(m.lastError, isNull);
    expect(server.signed['key_id'], 3);
  });

  test('network failure leaves the batch pending; a terminal 401 signs out',
      () async {
    server.drain(90);
    server.failPublish.add('network');
    final m = maintainer();
    await m.refresh();
    expect(m.lastError, isA<NetworkException>());
    expect(await bob.store.pendingKeyUpload(), isNotNull);

    var lost = 0;
    final revokedApi = ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: MockClient((_) async => http.Response(
          '{"error":{"code":"session_revoked","message":"revoked"}}', 401)),
      onTokens: (_) async {},
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: bob.userId,
        deviceId: bob.deviceId,
      ));
    final m2 = PrekeyMaintainer(
      api: revokedApi,
      store: bob.store,
      keys: DeviceKeyStore(bob.kv, bob.userId),
      onSessionLost: () async => lost++,
    );
    await m2.refresh();
    expect(lost, 1);
    expect(await bob.store.pendingKeyUpload(), isNotNull);

    // When signed out (no session), scoped requests fail locally without
    // firing onSessionLost or dropping the pending batch.
    var lostSignedOut = 0;
    final signedOutApi =
        ApiClient(baseUrl: 'https://api.example.test', onTokens: (_) async {});
    final m3 = PrekeyMaintainer(
      api: signedOutApi,
      store: bob.store,
      keys: DeviceKeyStore(bob.kv, bob.userId),
      onSessionLost: () async => lostSignedOut++,
    );
    await m3.refresh();
    expect(lostSignedOut, 0);
    expect(m3.lastError, isA<SessionReplacedException>());
    expect(await bob.store.pendingKeyUpload(), isNotNull);
  });

  test('re-import from secure storage keeps counters and the rotated keys', () async {
    server.drain(90);
    now = now.add(const Duration(days: 8));
    await maintainer().refresh();
    final next = await bob.store.nextKeyIds();
    expect(next, (prekey: 191, kyber: 193, signed: 3));

    // The database is lost (e.g. reinstall); secure storage is the source.
    await bob.close();
    for (final f in tmp.listSync()) {
      f.deleteSync(recursive: true);
    }
    await bob.open();
    expect(await bob.store.nextKeyIds(), next);
    // Which keys the server hands out is not known after an import: both the
    // current and the previous ones are kept, not retired yet ...
    final lastResort = server.lastResort['key_id'] as int;
    expect(await ids('signed_prekeys', 'retired_at IS NULL'), {1, 2});
    expect(await ids('kyber_prekeys', 'is_last_resort = 1 AND retired_at IS NULL'),
        {101, lastResort});
    expect(await bob.store.keysRotatedAt(), DateTime.fromMillisecondsSinceEpoch(0));

    // ... and the next run rotates, then both start their grace period.
    await maintainer().refresh();
    expect(server.signed['key_id'], 3);
    expect(await ids('signed_prekeys', 'retired_at IS NULL'), {3});
    expect(await ids('signed_prekeys', 'retired_at IS NOT NULL'), {1, 2});
    expect(await ids('kyber_prekeys', 'is_last_resort = 1 AND retired_at IS NOT NULL'),
        {101, lastResort});
  });

  group('one-time prekey replacement after database loss', () {
    Future<void> loseDatabase() async {
      await bob.close();
      for (final f in tmp.listSync()) {
        if (f.path.contains('bob')) f.deleteSync(recursive: true);
      }
      await bob.open();
    }

    test('first import right after registration sets no replace mark and does '
        'no extra publish', () async {
      expect(await bob.store.needsOneTimePrekeyReplace(), isFalse);
      await maintainer().refresh();
      expect(server.publishes, isEmpty);
      expect(await bob.store.needsOneTimePrekeyReplace(), isFalse);
    });

    test('database lost before first publish: replaces all stale server keys '
        'and a new peer decrypts on the first try', () async {
      // Bob has never published yet (nextPrekeyId == null), but open() already
      // dropped one-time prekeys from secure storage.
      final active = (await DeviceKeyStore(bob.kv, bob.userId).active())!;
      expect(active.nextPrekeyId, isNull);
      expect(active.prekeys, isEmpty);
      expect(active.kyberPrekeys, isEmpty);

      final oldEcIds = Set<int>.from(server.ec.keys);
      final oldKemIds = Set<int>.from(server.kem.keys);
      expect(oldEcIds, hasLength(100));
      expect(oldKemIds, hasLength(100));

      await loseDatabase();
      expect(await bob.store.needsOneTimePrekeyReplace(), isTrue);

      // Even though the server still reports 100/100 keys, the first publish
      // sends a full target batch with replace_one_time: true and rotates
      // signed/last-resort keys.
      await maintainer().refresh();
      expect(server.publishes, hasLength(1));
      final p = server.publishes.single;
      expect(p['replace_one_time'], isTrue);
      expect(keyIds(p, 'one_time_prekeys'), hasLength(100));
      expect(keyIds(p, 'pq_one_time_prekeys'), hasLength(100));
      expect(p['signed_prekey'], isNotNull);
      expect(p['pq_last_resort_prekey'], isNotNull);
      expect(await bob.store.needsOneTimePrekeyReplace(), isFalse);
      expect(await bob.store.pendingKeyUpload(), isNull);

      // No old one-time keys remain on the server and no ids were reused.
      expect(server.ec.keys.toSet().intersection(oldEcIds), isEmpty);
      expect(server.kem.keys.toSet().intersection(oldKemIds), isEmpty);
      expect(server.counts, {'one_time_prekeys': 100, 'pq_one_time_prekeys': 100});

      // A new peer claims a bundle and sends the first message: decrypts on
      // the first try.
      final alice = Party('alice', 'dev-alice', tmp.path);
      await alice.init();
      addTearDown(alice.close);
      await alice.addContact(bob);
      await bob.addContact(alice);

      final ct = await alice.encryptFor(bob, 'привет с первого раза',
          bundle: server.claim());
      expect(await bob.decryptFrom(alice, ct), 'привет с первого раза');

      // Subsequent publishes go out without replace_one_time.
      server.drain(85);
      await maintainer().refresh();
      expect(server.publishes, hasLength(2));
      expect(server.publishes.last.containsKey('replace_one_time'), isFalse);
    });

    test('database lost after a publish (even if secure storage somehow kept '
        'one-time keys): nextPrekeyId != null still triggers replacement',
        () async {
      server.drain(90);
      await maintainer().refresh();
      final active = (await DeviceKeyStore(bob.kv, bob.userId).active())!;
      expect(active.nextPrekeyId, isNotNull);
      // Simulate one-time keys still present in secure storage alongside
      // nextPrekeyId != null.
      await bob.kv.write(
        DeviceKeyStore.activeKeyFor(bob.userId),
        jsonEncode(active
            .copyWith(
              prekeys: [bob.keys.prekeys.first],
              kyberPrekeys: [bob.keys.kyberPrekeys.first],
            )
            .toJson()),
      );

      await loseDatabase();
      expect(await bob.store.needsOneTimePrekeyReplace(), isTrue);
      // Re-open also dropped the leftover one-time keys from secure storage.
      final cleaned = (await DeviceKeyStore(bob.kv, bob.userId).active())!;
      expect(cleaned.prekeys, isEmpty);
      expect(cleaned.kyberPrekeys, isEmpty);

      await maintainer().refresh();
      expect(server.publishes.last['replace_one_time'], isTrue);
      expect(await bob.store.needsOneTimePrekeyReplace(), isFalse);
    });

    test('interrupted dropActivePrekeys is retried on next SignalStore.open',
        () async {
      // Simulate a crash between initial import and dropActivePrekeys by
      // restoring the initial material with one-time keys into secure storage.
      await bob.kv.write(
        DeviceKeyStore.activeKeyFor(bob.userId),
        jsonEncode(bob.keys.toJson()),
      );
      expect((await DeviceKeyStore(bob.kv, bob.userId).active())!.prekeys,
          isNotEmpty);

      await bob.close();
      await bob.open();
      final after = (await DeviceKeyStore(bob.kv, bob.userId).active())!;
      expect(after.prekeys, isEmpty);
      expect(after.kyberPrekeys, isEmpty);
      // Same device_id in existing DB: no re-import and no replace mark.
      expect(await bob.store.needsOneTimePrekeyReplace(), isFalse);
    });

    test('mark survives restart before send, network error, lost response and '
        'server failure until 200', () async {
      await loseDatabase();
      expect(await bob.store.needsOneTimePrekeyReplace(), isTrue);

      // Restart before any publish ran: mark survives.
      await bob.close();
      await bob.open();
      expect(await bob.store.needsOneTimePrekeyReplace(), isTrue);

      // Network failure during publish: batch stays pending, mark stays set.
      server.failPublish.add('network');
      await maintainer().refresh();
      expect(await bob.store.needsOneTimePrekeyReplace(), isTrue);
      final pending = (await bob.store.pendingKeyUpload())!;
      expect(pending['replace_one_time'], isTrue);

      // Restart after pending batch was stored: same batch_id is retried.
      await bob.close();
      await bob.open();
      expect(await bob.store.needsOneTimePrekeyReplace(), isTrue);

      // Lost response (server applied it, client timed out): mark stays set.
      server.failPublish.add('lost');
      await maintainer().refresh();
      expect(await bob.store.needsOneTimePrekeyReplace(), isTrue);
      expect(server.counts, {'one_time_prekeys': 100, 'pq_one_time_prekeys': 100});
      server.drain(5); // 5 new keys claimed before retry

      // Retry with the same batch_id succeeds -> mark cleared, claimed keys
      // stay gone.
      await maintainer().refresh();
      expect(server.publishes.map((p) => p['batch_id']),
          [pending['batch_id'], pending['batch_id']]);
      expect(server.counts, {'one_time_prekeys': 95, 'pq_one_time_prekeys': 95});
      expect(await bob.store.needsOneTimePrekeyReplace(), isFalse);
      expect(await bob.store.pendingKeyUpload(), isNull);
    });

    test('prekey_limit on replace: room uses full limit, flag is preserved, '
        'and empty one-time list with flag is still sent', () async {
      // Fill server to 500/500 with stale keys, then lose DB.
      for (var i = 0; i < 400; i++) {
        server.ec[10000 + i] = server.ec.values.first;
        server.kem[10000 + i] = server.kem.values.first;
      }
      expect(server.counts, {'one_time_prekeys': 500, 'pq_one_time_prekeys': 500});
      await loseDatabase();

      // Case 1: server rejects attempt 0 with prekey_limit even though count
      // is 500. Trimming must use full serverMax (not 500 - count = 0) and
      // keep replace_one_time: true.
      server.failPublish.add('limit');
      final m = maintainer();
      await m.refresh();
      expect(m.lastError, isNull);
      expect(server.publishes, hasLength(2));
      expect(server.publishes[1]['replace_one_time'], isTrue);
      expect(keyIds(server.publishes[1], 'one_time_prekeys'), hasLength(100));
      expect(keyIds(server.publishes[1], 'pq_one_time_prekeys'), hasLength(100));
      expect(server.counts, {'one_time_prekeys': 100, 'pq_one_time_prekeys': 100});
      expect(await bob.store.needsOneTimePrekeyReplace(), isFalse);

      // Case 2: server has a lower limit (50 < 100) and pending upload has NO
      // signed/last-resort keys (only replace_one_time: true + one-time keys).
      // After trimming to 0 one-time keys, the empty batch with
      // replace_one_time: true is STILL sent so stale keys are deleted.
      await loseDatabase();
      server.limit = 50;
      await bob.store.prepareKeyUpload(
        ecCount: 100,
        kemCount: 100,
        rotate: false,
        replaceOneTime: true,
        now: now,
      );
      server.publishes.clear();
      await maintainer(policy: const PrekeyPolicy(lowWater: 0)).refresh();
      // The pending batch (no signed/last-resort keys) went through 3 attempts:
      // 100 -> trimmed to serverMax (100) -> trimmed to 0 with replace_one_time: true.
      // Because keysRotatedAt was 0 on re-import, the second part of _cycle
      // then ran a normal rotation (without replace_one_time).
      expect(server.publishes.length, greaterThanOrEqualTo(3));
      final emptyReplace = server.publishes[2];
      expect(emptyReplace['replace_one_time'], isTrue);
      expect(emptyReplace['signed_prekey'], isNull);
      expect(emptyReplace['pq_last_resort_prekey'], isNull);
      expect(keyIds(emptyReplace, 'one_time_prekeys'), isEmpty);
      expect(keyIds(emptyReplace, 'pq_one_time_prekeys'), isEmpty);
      expect(server.counts, {'one_time_prekeys': 0, 'pq_one_time_prekeys': 0});
      expect(await bob.store.needsOneTimePrekeyReplace(), isFalse);
      for (final followUp in server.publishes.skip(3)) {
        expect(followUp.containsKey('replace_one_time'), isFalse);
      }

      // Case 3: server rejects all 3 attempts -> batch abandoned, mark stays.
      await loseDatabase();
      server.failPublish.addAll(['limit', 'limit', 'limit']);
      final m3 = maintainer();
      await m3.refresh();
      expect((m3.lastError as ApiException).code, 'prekey_limit');
      expect(await bob.store.pendingKeyUpload(), isNull);
      expect(await bob.store.needsOneTimePrekeyReplace(), isTrue);
    });
  });

  test('a clock set back does not block the rotation', () async {
    await bob.db.db.update(
        'kv',
        {
          'value': Uint8List.fromList(
              '${now.add(const Duration(days: 365)).millisecondsSinceEpoch}'.codeUnits)
        },
        where: 'key = ?',
        whereArgs: [SignalStore.keysRotatedAtKey]);
    await maintainer().refresh();
    expect(server.signed['key_id'], 2);
  });
}
