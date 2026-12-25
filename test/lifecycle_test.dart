import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/lifecycle.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/chat/push.dart';
import 'package:messenger/config.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/prekey_maintainer.dart';
import 'package:messenger/providers.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'support/lifecycle.dart';
import 'support/test_db.dart';

/// A WebSocket the test closes as the server would.
class _FakeSocket implements WebSocketChannel {
  final _in = StreamController<dynamic>();

  @override
  Future<void> get ready => Future<void>.value();

  @override
  Stream<dynamic> get stream => _in.stream;

  @override
  WebSocketSink get sink => _FakeSink(this);

  @override
  int? get closeCode => 1006;

  @override
  String? get closeReason => null;

  @override
  String? get protocol => null;

  Future<void> drop() => _in.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSink implements WebSocketSink {
  _FakeSink(this.socket);
  final _FakeSocket socket;

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    if (!socket._in.isClosed) await socket._in.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Deterministic fake timer clock for both periodic and one-shot timers.
class _FakeClock {
  Duration _now = Duration.zero;
  final _timers = <_FakeTimer>[];
  final _oneShotScheduled = <Completer<_FakeTimer>>[];

  Timer createPeriodic(Duration period, void Function(Timer) callback) {
    assert(period > Duration.zero);
    final t = _FakeTimer(
      period: period,
      nextFire: _now + period,
      periodic: true,
      onFire: callback,
    );
    _timers.add(t);
    return t;
  }

  Timer createOneShot(Duration delay, void Function() callback) {
    final t = _FakeTimer(
      period: delay,
      nextFire: _now + delay,
      periodic: false,
      onFire: (_) => callback(),
    );
    _timers.add(t);
    if (_oneShotScheduled.isNotEmpty) {
      _oneShotScheduled.removeAt(0).complete(t);
    }
    return t;
  }

  /// Waits until the next one-shot timer is scheduled (or returns the most
  /// recently scheduled active one if already present).
  Future<_FakeTimer> nextOneShot() {
    for (final t in _timers) {
      if (!t.periodic && t.isActive) return Future.value(t);
    }
    final c = Completer<_FakeTimer>();
    _oneShotScheduled.add(c);
    return c.future.timeout(const Duration(seconds: 10));
  }

  /// Advances fake time by [delta], firing every active timer whose deadline
  /// is reached in chronological order.
  void elapse(Duration delta) {
    final target = _now + delta;
    while (true) {
      _FakeTimer? earliest;
      for (final t in _timers) {
        if (!t.isActive || t.nextFire > target) continue;
        if (earliest == null || t.nextFire < earliest.nextFire) {
          earliest = t;
        }
      }
      if (earliest == null) break;
      _now = earliest.nextFire;
      if (earliest.periodic) {
        earliest.nextFire = _now + earliest.period;
      } else {
        earliest._active = false;
      }
      earliest._tick++;
      earliest.onFire(earliest);
    }
    _now = target;
    _timers.removeWhere((t) => !t.isActive);
  }
}

class _FakeTimer implements Timer {
  _FakeTimer({
    required this.period,
    required this.nextFire,
    required this.periodic,
    required this.onFire,
  });

  final Duration period;
  Duration nextFire;
  final bool periodic;
  final void Function(Timer) onFire;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() => _active = false;
}

/// Captures background sync futures reported by `syncObserverProvider` so tests
/// can await exact completion instead of sleeping or polling.
class _SyncLog {
  final _queues = <String, List<Future<void>>>{};
  final _waiters = <String, List<Completer<Future<void>>>>{};

  void record(String kind, Future<void> work) {
    final waiters = _waiters[kind];
    if (waiters != null && waiters.isNotEmpty) {
      waiters.removeAt(0).complete(work);
    } else {
      (_queues[kind] ??= []).add(work);
    }
  }

  Future<void> next(String kind) async {
    final q = _queues[kind];
    final Future<void> work;
    if (q != null && q.isNotEmpty) {
      work = q.removeAt(0);
    } else {
      final c = Completer<Future<void>>();
      (_waiters[kind] ??= []).add(c);
      work = await c.future.timeout(const Duration(seconds: 10));
    }
    await work.timeout(const Duration(seconds: 10));
  }

  int pending(String kind) => _queues[kind]?.length ?? 0;
}

void main() {
  group('ForegroundSync', () {
    late int resumed, ticks;
    late _FakeClock clock;
    late ForegroundSync sync;

    ForegroundSync make(AppLifecycleState initial) => sync = ForegroundSync(
          initial: initial,
          keyCheckEvery: const Duration(milliseconds: 50),
          onResumed: () => resumed++,
          onKeyTimer: () => ticks++,
          createTimer: clock.createPeriodic,
        );

    setUp(() {
      resumed = 0;
      ticks = 0;
      clock = _FakeClock();
    });
    tearDown(() => sync.dispose());

    test('on screen at start: the key timer runs, no catch-up', () {
      make(AppLifecycleState.resumed);
      clock.elapse(const Duration(milliseconds: 180));
      expect(resumed, 0);
      expect(ticks, 3);
    });

    test('paused, hidden, inactive start nothing and stop the timer', () {
      make(AppLifecycleState.resumed);
      sync.onLifecycle(AppLifecycleState.inactive);
      expect(sync.timerActive, isFalse);
      sync.onLifecycle(AppLifecycleState.hidden);
      sync.onLifecycle(AppLifecycleState.paused);
      clock.elapse(const Duration(seconds: 5));
      expect(ticks, 0);
      expect(resumed, 0);
    });

    test('inactive and back (system dialog): timer restarts, no catch-up', () {
      make(AppLifecycleState.resumed);
      sync.onLifecycle(AppLifecycleState.inactive);
      sync.onLifecycle(AppLifecycleState.resumed);
      expect(resumed, 0);
      expect(sync.timerActive, isTrue);
      // Going to the background passes through inactive on both platforms.
      sync.onLifecycle(AppLifecycleState.inactive);
      sync.onLifecycle(AppLifecycleState.hidden);
      sync.onLifecycle(AppLifecycleState.inactive);
      sync.onLifecycle(AppLifecycleState.resumed);
      expect(resumed, 1);
    });

    test('back on screen: catch-up once and the timer again', () {
      make(AppLifecycleState.paused);
      expect(sync.timerActive, isFalse);
      sync.onLifecycle(AppLifecycleState.resumed);
      sync.onLifecycle(AppLifecycleState.resumed); // no change, no second run
      expect(resumed, 1);
      clock.elapse(const Duration(milliseconds: 180));
      expect(ticks, 3);
    });

    test('disposed: nothing runs any more', () {
      make(AppLifecycleState.resumed);
      sync.dispose();
      sync.onLifecycle(AppLifecycleState.paused);
      sync.onLifecycle(AppLifecycleState.resumed);
      clock.elapse(const Duration(seconds: 5));
      expect(resumed, 0);
      expect(ticks, 0);
    });
  });

  group('messengerProvider follows the app lifecycle', () {
    late Directory tmp;
    late MemoryStore kv;
    late List<String> requests;
    late List<_FakeSocket> sockets;
    late List<Map<String, String>> socketHeaders;
    late _FakeClock clock;
    late _SyncLog syncLog;
    late ProviderContainer c;
    late ManualLifecycle lifecycle;
    late bool disposed;

    int count(String path) => requests.where((r) => r == path).length;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('lifecycle_test');
      kv = MemoryStore();
      requests = [];
      sockets = [];
      socketHeaders = [];
      clock = _FakeClock();
      syncLog = _SyncLog();
      disposed = false;
      await AuthStore(kv)
          .saveDevice(const DeviceCredentials('u1', 'd1', 'secret'));
      await AuthStore(kv).saveSession(SessionTokens(
        accessToken: 'a',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'r',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: 'u1',
        deviceId: 'd1',
      ));
      final keys = DeviceKeyStore(kv, 'u1');
      await keys.activate(await keys.pendingOrGenerate());

      final client = MockClient((req) async {
        requests.add(req.url.path);
        http.Response json(Object body) => http.Response(jsonEncode(body), 200);
        switch (req.url.path) {
          case '/v1/contacts':
            return json({'contacts': []});
          case '/v1/groups':
            return json({'groups': []});
          case '/v1/group-invites':
            return json({'invites': []});
          case '/v1/blocks':
            return http.Response('{"blocks":[]}', 200);
          case '/v1/inbox':
            return json({'envelopes': [], 'has_more': false});
          case '/v1/keys/count':
            return json({'one_time_prekeys': 100, 'pq_one_time_prekeys': 100});
          case '/v1/keys/publish':
            return json({'one_time_prekeys': 100, 'pq_one_time_prekeys': 100});
          case '/v1/envelopes':
            return http.Response(
                jsonEncode({
                  'message_id': 'm1',
                  'accepted_at': DateTime.now().toUtc().toIso8601String(),
                  'status': 'accepted',
                  'envelopes': [],
                }),
                201);
          case '/v1/session/logout':
            return http.Response('', 204);
        }
        return http.Response('{"error":{"code":"not_found"}}', 404);
      });

      c = ProviderContainer(overrides: [
        keyValueStoreProvider.overrideWithValue(kv),
        httpClientProvider.overrideWithValue(client),
        pushGatewayProvider.overrideWithValue(const NoopPushGateway()),
        dbOpenerProvider.overrideWithValue(ffiOpener),
        dbDirectoryProvider.overrideWithValue(tmp.path),
        liveEventsProvider.overrideWithValue(true),
        socketConnectorProvider.overrideWithValue((uri, headers) {
          socketHeaders.add(headers);
          final s = _FakeSocket();
          sockets.add(s);
          return s;
        }),
        prekeyPolicyProvider.overrideWithValue(
            const PrekeyPolicy(checkEvery: Duration(milliseconds: 200))),
        periodicTimerProvider.overrideWithValue(clock.createPeriodic),
        reconnectTimerProvider.overrideWithValue(clock.createOneShot),
        syncObserverProvider.overrideWithValue(syncLog.record),
        appLifecycleProvider.overrideWith(ManualLifecycle.new),
      ]);
      lifecycle = c.read(appLifecycleProvider.notifier) as ManualLifecycle;
    });

    tearDown(() async {
      c.dispose();
      if (!disposed) {
        await syncLog.next('dispose');
      }
      await tmp.delete(recursive: true);
    });

    Future<Messenger> messenger() async {
      final done = Completer<Messenger>();
      final sub = c.listen(messengerProvider, (_, next) {
        final m = next.value;
        if (m != null && !done.isCompleted) done.complete(m);
      }, fireImmediately: true);
      final m = await done.future.timeout(const Duration(seconds: 10));
      sub.close();
      return m;
    }

    test('resumed: inbox, outbox and keys; paused: nothing', () async {
      final m = await messenger();
      // Wait for the entire start-up catch-up (inbox, outbox, held retry,
      // prekeys) to finish before pausing.
      await syncLog.next('catchUp');
      expect(count('/v1/inbox'), 1);
      expect(count('/v1/keys/count'), 1);
      // The WebSocket upgrade carries the app version too.
      expect(socketHeaders.first[clientVersionHeader], appVersion);

      lifecycle.set(AppLifecycleState.paused);
      // Something to send that nobody has flushed yet.
      await m.repo.db.insert('outbox', {
        'client_message_id': 'c1',
        'message_id': '',
        'peer': 'u2',
        'device_id': 'd2',
        'ciphertext': Uint8List.fromList([3, 1, 2]),
        'created_at': DateTime.now().millisecondsSinceEpoch,
        'silent': 1,
      });
      // Advance fake time well past the 200 ms key timer period: while paused,
      // the key timer is stopped and nothing runs.
      clock.elapse(const Duration(seconds: 1));
      await Future<void>.delayed(Duration.zero);
      expect(count('/v1/inbox'), 1);
      expect(count('/v1/envelopes'), 0);
      expect(count('/v1/keys/count'), 1);
      expect(syncLog.pending('keyTimer'), 0);

      lifecycle.set(AppLifecycleState.resumed);
      await syncLog.next('resumed');
      expect(count('/v1/inbox'), 2);
      expect(count('/v1/envelopes'), 1);
      expect(count('/v1/keys/count'), 2);
      expect(sockets, hasLength(1)); // still connected: no new socket
    });

    test('resumed with the socket down: reconnect without waiting', () async {
      await messenger();
      await syncLog.next('catchUp');
      expect(count('/v1/inbox'), 1);

      lifecycle.set(AppLifecycleState.paused);
      // The server drops the socket while the app is in the background: the
      // channel schedules its 1 s back-off timer instead of reconnecting now.
      await sockets.single.drop();
      final backoff = await clock.nextOneShot();
      expect(backoff.period, const Duration(seconds: 1));
      expect(backoff.isActive, isTrue);
      expect(sockets, hasLength(1));

      // Returning to foreground cancels the back-off timer and reconnects
      // immediately (without advancing the clock).
      lifecycle.set(AppLifecycleState.resumed);
      await syncLog.next('catchUp');
      expect(backoff.isActive, isFalse);
      expect(sockets, hasLength(2));
      expect(count('/v1/inbox'), 2);
    });

    test('on screen the key timer checks keys; in the background it stops',
        () async {
      await messenger();
      await syncLog.next('catchUp');
      expect(count('/v1/keys/count'), 1);

      clock.elapse(const Duration(milliseconds: 200));
      await syncLog.next('keyTimer');
      clock.elapse(const Duration(milliseconds: 200));
      await syncLog.next('keyTimer');
      expect(count('/v1/keys/count'), 3);

      lifecycle.set(AppLifecycleState.hidden);
      clock.elapse(const Duration(seconds: 5));
      await Future<void>.delayed(Duration.zero);
      expect(syncLog.pending('keyTimer'), 0);
      expect(count('/v1/keys/count'), 3);
    });

    test('after sign-out the lifecycle listener and key timer are gone',
        () async {
      await messenger();
      await syncLog.next('catchUp');
      await c.read(authProvider.notifier).signOut();
      await syncLog.next('dispose');
      disposed = true;
      expect(await c.read(messengerProvider.future), isNull);

      requests.clear();
      lifecycle.set(AppLifecycleState.paused);
      lifecycle.set(AppLifecycleState.resumed);
      clock.elapse(const Duration(seconds: 5));
      await Future<void>.delayed(Duration.zero);
      expect(requests, isEmpty);
      expect(sockets.length, 1);
    });
  });
}
