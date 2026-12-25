import 'dart:async';
import 'dart:convert';

import '../api/api_client.dart';
import 'device_keys.dart';
import 'signal_store.dart';

/// Thresholds and periods of [PrekeyMaintainer]. Configurable so that tests
/// (unit and end-to-end) can exercise every branch quickly.
class PrekeyPolicy {
  const PrekeyPolicy({
    this.lowWater = 20,
    this.target = 100,
    this.serverMax = 500,
    this.rotateEvery = const Duration(days: 7),
    this.grace = const Duration(days: 30),
    this.checkEvery = const Duration(hours: 6),
    this.preKeyCheckInterval = const Duration(minutes: 1),
  });

  /// Replenish when fewer one-time prekeys of any kind remain on the server.
  final int lowWater;

  /// Top up each kind to this many.
  final int target;

  /// The server keeps at most this many one-time prekeys per kind
  /// (`MaxOneTimePrekeys`); more is rejected with `prekey_limit`.
  final int serverMax;

  /// How often the signed and last-resort Kyber prekeys are replaced.
  final Duration rotateEvery;

  /// How long a replaced signed / last-resort prekey is kept: PreKey messages
  /// encrypted with a bundle claimed before the rotation may still arrive.
  final Duration grace;

  /// While the app is in the foreground, keys are checked this often (the
  /// timer stops in the background and on sign-out).
  final Duration checkEvery;

  /// A PreKey message triggers a check at most this often (measured from the
  /// start of the last check, whatever triggered it). A PreKey message inside
  /// the window schedules one check at its end.
  final Duration preKeyCheckInterval;
}

/// Keeps this device's prekeys on the server (Ф-13): replenishes one-time EC
/// and Kyber prekeys and rotates the signed and last-resort Kyber prekeys.
///
/// Each run:
/// 1. publishes a pending batch left by an earlier run (lost response, crash
///    or no network): the same batch, never a new one;
/// 2. deletes signed / last-resort prekeys retired longer than the grace period;
/// 3. reads `GET /v1/keys/count`; when a kind is below [PrekeyPolicy.lowWater]
///    or a rotation is due, generates a batch, stores it locally (private
///    records, id counters, pending upload in one transaction), records the
///    next ids and the new keys in secure storage, publishes it and clears the
///    pending upload.
///
/// [refresh] is safe to call any time and never throws: one run at a time,
/// and a call during a run makes the run repeat once it is done.
class PrekeyMaintainer {
  PrekeyMaintainer({
    required ApiClient api,
    required this.store,
    required this.keys,
    this.policy = const PrekeyPolicy(),
    this.onSessionLost,
    DateTime Function()? clock,
  })  : api = api.forAccount(keys.userId),
        _now = clock ?? DateTime.now;

  final ApiClient api;
  final SignalStore store;
  final DeviceKeyStore keys;
  final PrekeyPolicy policy;
  final Future<void> Function()? onSessionLost;
  final DateTime Function() _now;

  Future<void>? _running;
  static const _disposeWait = Duration(seconds: 5);
  bool _again = false;
  bool _disposed = false;

  /// Time since the last check started (monotonic, unlike [_now]); not
  /// running until the first check.
  final _sinceCheck = Stopwatch();
  Timer? _deferred;

  /// The error of the last failed cycle (for tests and diagnostics).
  Object? lastError;

  /// Stops after the current step; completes when the run in progress has
  /// ended (at most a few seconds), so the database can be closed after it.
  Future<void> dispose() async {
    _disposed = true;
    _deferred?.cancel();
    final running = _running;
    if (running != null) {
      await running.timeout(_disposeWait, onTimeout: () {});
    }
  }

  /// Checks and, if needed, replenishes and rotates. Completes when no more
  /// work is queued.
  Future<void> refresh() {
    if (_disposed) return Future<void>.value();
    _again = true;
    return _running ??= _loop();
  }

  /// After a PreKey message used one of this device's one-time prekeys:
  /// checks now unless a check started less than
  /// [PrekeyPolicy.preKeyCheckInterval] ago; then one check is scheduled for
  /// the end of that window instead, so the reason is not lost. A burst of
  /// PreKey messages (all messages of a new contact until this device
  /// replies) costs one `/v1/keys/count` per window.
  void refreshAfterPreKey() {
    if (_disposed || (_deferred?.isActive ?? false)) return;
    final left = _sinceCheck.isRunning
        ? policy.preKeyCheckInterval - _sinceCheck.elapsed
        : Duration.zero;
    if (left <= Duration.zero) {
      unawaited(refresh());
    } else {
      _deferred = Timer(left, () {
        _deferred = null;
        unawaited(refresh());
      });
    }
  }

  Future<void> _loop() async {
    try {
      // Let the caller's `??=` store this future before anything completes.
      await Future<void>.value();
      while (_again && !_disposed) {
        _again = false;
        // This check starts after every PreKey message seen so far, so a
        // deferred check has nothing left to cover.
        _deferred?.cancel();
        _deferred = null;
        _sinceCheck
          ..reset()
          ..start();
        try {
          await _cycle();
          lastError = null;
        } on ApiException catch (e) {
          lastError = e;
          if (e.isSessionTerminal) {
            try {
              await onSessionLost?.call();
            } on Object {
              // Never propagate out of background key maintenance.
            }
            return;
          }
        } on Object catch (e) {
          // Network, storage or crypto failure: the next trigger (start,
          // reconnect, PreKey message) retries; a pending batch goes first.
          lastError = e;
        }
      }
    } finally {
      // No await between the last check of `_again` and here: a call that
      // came in during the run was seen by the loop.
      _running = null;
    }
  }

  Future<void> _cycle() async {
    final started = _now();
    await store.deleteRetiredKeys(started.subtract(policy.grace), now: started);
    final pending = await store.pendingKeyUpload();
    if (pending != null) {
      await _publish(pending);
    }
    if (_disposed) return;

    final replaceOneTime = await store.needsOneTimePrekeyReplace();
    final count = await api.authGet('/v1/keys/count');
    final ec = count['one_time_prekeys'] as int? ?? 0;
    final kem = count['pq_one_time_prekeys'] as int? ?? 0;
    final rotatedAt = await store.keysRotatedAt();
    final now = _now();
    // Also when the stored time lies ahead (the clock was set back).
    final rotate = replaceOneTime ||
        rotatedAt == null ||
        rotatedAt.isAfter(now) ||
        !now.isBefore(rotatedAt.add(policy.rotateEvery));
    final replenish =
        replaceOneTime || ec < policy.lowWater || kem < policy.lowWater;
    if (!rotate && !replenish) return;
    final goal =
        policy.target < policy.serverMax ? policy.target : policy.serverMax;
    int topUp(int have) =>
        replaceOneTime ? goal : (replenish && have < goal ? goal - have : 0);
    if (_disposed) return;
    final upload = await store.prepareKeyUpload(
      ecCount: topUp(ec),
      kemCount: topUp(kem),
      rotate: rotate,
      replaceOneTime: replaceOneTime,
      now: now,
    );
    await _publish(upload);
  }

  /// Publishes [upload] (stored as pending). On `prekey_limit` the batch was
  /// rejected as a whole: first it is trimmed to the room left under
  /// [PrekeyPolicy.serverMax], then (if the server's limit is lower still) to
  /// no one-time keys at all; if even that is rejected, it is abandoned (the
  /// rotation is retried on the next run). Private records of dropped keys
  /// are kept. Other errors propagate and leave the batch pending for the
  /// next run.
  Future<void> _publish(Map<String, dynamic> upload) async {
    var batch = upload;
    for (var attempt = 0;; attempt++) {
      await _recordInSecureStorage(batch);
      try {
        await api.authPost('/v1/keys/publish', batch);
        await store.finishKeyUpload(batch, _now());
        return;
      } on ApiException catch (e) {
        if (e.code != 'prekey_limit') rethrow;
        if (attempt >= 2) {
          await store.abandonKeyUpload(batch, _now());
          rethrow;
        }
      }
      final replacing = batch['replace_one_time'] == true;
      if (attempt == 0) {
        if (replacing) {
          // Old keys will be deleted on replacement, so room is the full limit.
          batch = await store.trimKeyUpload(batch,
              maxEc: policy.serverMax, maxKem: policy.serverMax);
        } else {
          final count = await api.authGet('/v1/keys/count');
          batch = await store.trimKeyUpload(batch,
              maxEc: policy.serverMax - (count['one_time_prekeys'] as int? ?? 0),
              maxKem:
                  policy.serverMax - (count['pq_one_time_prekeys'] as int? ?? 0));
        }
      } else {
        batch = await store.trimKeyUpload(batch, maxEc: 0, maxKem: 0);
      }
      if (!replacing &&
          batch['signed_prekey'] == null &&
          batch['pq_last_resort_prekey'] == null &&
          (batch['one_time_prekeys'] as List).isEmpty &&
          (batch['pq_one_time_prekeys'] as List).isEmpty) {
        await store.finishKeyUpload(batch, _now());
        return;
      }
    }
  }

  /// Before the server can hand out a key of [upload]: secure storage (the
  /// import source if the database is lost) gets the next free ids and the
  /// new signed / last-resort prekeys, so a re-import never reuses a
  /// published id and has the keys the server hands out.
  Future<void> _recordInSecureStorage(Map<String, dynamic> upload) async {
    Future<KeyRecord?> record(String field, {bool kyber = false}) async {
      final k = upload[field] as Map<String, dynamic>?;
      if (k == null) return null;
      final id = k['key_id'] as int;
      final rec = await store.keyRecord(id, kyber: kyber);
      if (rec == null) throw StateError('private $field $id is missing');
      return KeyRecord(id, rec, base64Decode(k['public_key'] as String),
          base64Decode(k['signature'] as String));
    }

    final next = await store.nextKeyIds();
    await keys.recordPublish(
      nextPrekeyId: next.prekey,
      nextKyberPrekeyId: next.kyber,
      nextSignedPrekeyId: next.signed,
      signed: await record('signed_prekey'),
      lastResort: await record('pq_last_resort_prekey', kyber: true),
    );
  }
}
