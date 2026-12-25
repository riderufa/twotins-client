import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/auth/passkeys.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/events.dart';
import 'package:messenger/chat/lifecycle.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/chat/push.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/prekey_maintainer.dart';
import 'package:messenger/providers.dart';
import 'package:messenger/storage/app_db.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:sqflite_sqlcipher/sqlite_api.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'support/lifecycle.dart';
import 'support/signal_party.dart';
import 'support/test_db.dart';

/// Passkey gateway fake that supports multiple accounts and arbitrary
/// `userHandle` encodings (base64url, padded, standard base64, missing).
class _MultiPasskeys implements PasskeyGateway {
  String? nextCreateHandle;
  String? nextLoginHandle;
  int creates = 0;
  int gets = 0;

  @override
  Future<Map<String, dynamic>> create(Map<String, dynamic> options) async {
    creates++;
    return {'id': 'cred-$creates', 'type': 'public-key', 'response': {}};
  }

  @override
  Future<Map<String, dynamic>> get(Map<String, dynamic> options) async {
    gets++;
    return {
      'id': 'cred-$gets',
      'type': 'public-key',
      'response': {
        if (nextLoginHandle != null) 'userHandle': nextLoginHandle,
      },
    };
  }
}

/// Multi-account fake server tracking per-account devices, handles, sessions,
/// and request logs.
class _MultiAccountServer {
  final requests = <http.Request>[];
  final loggedOutTokens = <String>[];

  /// Maps canonical handle -> userId.
  final handleToUser = <String, String>{};

  /// Maps userId -> active (deviceId, deviceSecret, identityKey).
  final devices = <String, ({String id, String secret, String identityKey})>{};

  /// Next account created by `/v1/passkeys/register/*`.
  String nextRegisterUserId = 'uA';
  String nextRegisterHandle = _b64u([0xFA, 0xFB, 0xFC, 0xFD, 0x01]);

  /// Overrides for error simulation.
  bool failNextDeviceRegister = false;
  bool failNextDeviceAlreadyBound = false;
  bool replaceNeedsFreshAuth = false;
  bool forceLoginUnbound = false;

  int _seq = 0;

  List<Map<String, dynamic>> bodies(String path) => [
        for (final r in requests)
          if (r.url.path == path)
            r.body.isEmpty ? {} : jsonDecode(r.body) as Map<String, dynamic>,
      ];

  Map<String, dynamic> _session(String userId, String? deviceId) {
    final n = ++_seq;
    return SessionTokens(
      accessToken: 'acc-$userId-$n',
      accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
      refreshToken: 'ref-$userId-$n',
      refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
      userId: userId,
      deviceId: deviceId,
    ).toJson();
  }

  String? _userFromAuth(http.Request req) {
    final auth = req.headers['Authorization'] ?? '';
    final m = RegExp(r'^Bearer acc-([^-]+)-').firstMatch(auth);
    return m?.group(1);
  }

  late final client = MockClient((req) async {
    requests.add(req);
    final body = req.body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(req.body) as Map<String, dynamic>;
    switch (req.url.path) {
      case '/v1/passkeys/register/options':
        return _json(200, {
          'ceremony_id': 'reg-${++_seq}',
          'options': {
            'challenge': 'Y2hhbGxlbmdl',
            'rpId': 'twotins.app',
            'user': {'id': nextRegisterHandle},
          },
        });
      case '/v1/passkeys/register/finish':
        final canonical = canonicalUserHandle(nextRegisterHandle)!;
        handleToUser[canonical] = nextRegisterUserId;
        return _json(201, _session(nextRegisterUserId, null));
      case '/v1/passkeys/login/options':
        return _json(200, {
          'ceremony_id': 'log-${++_seq}',
          'options': {'challenge': 'Y2hhbGxlbmdl', 'rpId': 'twotins.app'},
        });
      case '/v1/passkeys/login/finish':
        final cred = body['credential'] as Map<String, dynamic>;
        final resp = cred['response'] as Map<String, dynamic>? ?? const {};
        final canonical = canonicalUserHandle(resp['userHandle']);
        final uid = canonical == null ? null : handleToUser[canonical];
        if (uid == null) {
          return _err(401, 'passkey_invalid');
        }
        final active = devices[uid];
        final bound = !forceLoginUnbound &&
            active != null &&
            body['device_id'] == active.id &&
            body['device_secret'] == active.secret;
        return _json(200, _session(uid, bound ? active.id : null));
      case '/v1/devices':
        final uid = _userFromAuth(req)!;
        if (failNextDeviceRegister) {
          failNextDeviceRegister = false;
          return _err(500, 'internal');
        }
        if (failNextDeviceAlreadyBound) {
          failNextDeviceAlreadyBound = false;
          return _err(409, 'device_already_bound');
        }
        if (devices.containsKey(uid)) {
          return _err(
              409, 'device_exists', {'active_device_id': devices[uid]!.id});
        }
        final id = 'dev-$uid-${++_seq}';
        final secret = 'sec-$uid-$_seq';
        devices[uid] = (
          id: id,
          secret: secret,
          identityKey: body['identity_key'] as String,
        );
        return _json(201, {'device_id': id, 'device_secret': secret});
      case '/v1/devices/replace':
        final uid = _userFromAuth(req)!;
        if (replaceNeedsFreshAuth) {
          replaceNeedsFreshAuth = false;
          return _err(403, 'fresh_auth_required');
        }
        final oldId = devices[uid]?.id ?? 'dev-old';
        final id = 'dev-$uid-${++_seq}';
        final secret = 'sec-$uid-$_seq';
        devices[uid] = (
          id: id,
          secret: secret,
          identityKey: body['identity_key'] as String,
        );
        return _json(201, {
          'device_id': id,
          'device_secret': secret,
          'replaced_device_id': oldId,
        });
      case '/v1/session/logout':
        final auth = req.headers['Authorization'] ?? '';
        loggedOutTokens.add(auth.replaceFirst('Bearer ', ''));
        return http.Response('', 204);
      case '/v1/me/delete':
        return http.Response('', 204);
      case '/v1/contacts':
        return _json(200, {'contacts': []});
      case '/v1/groups':
        return _json(200, {'groups': []});
      case '/v1/group-invites':
        return _json(200, {'invites': []});
      case '/v1/blocks':
        return _json(200, {'blocks': []});
      case '/v1/inbox':
        return _json(200, {'envelopes': [], 'has_more': false});
      case '/v1/keys/count':
        return _json(200, {'one_time_prekeys': 100, 'pq_one_time_prekeys': 100});
      case '/v1/devices/push-token':
        return http.Response('', 204);
    }
    return _err(404, 'not_found');
  });

  static http.Response _json(int status, Object body) =>
      http.Response(jsonEncode(body), status);

  static http.Response _err(int status, String code,
          [Map<String, dynamic>? details]) =>
      _json(status, {
        'error': {'code': code, 'message': code, 'details': ?details},
      });
}

String _b64u(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

class _FlakyStore implements KeyValueStore {
  _FlakyStore(this.inner);
  final MemoryStore inner;
  final failDeleteKeys = <String>{};

  @override
  Future<String?> read(String key) => inner.read(key);

  @override
  Future<void> write(String key, String? value) async {
    if (value == null && failDeleteKeys.contains(key)) {
      throw StateError('simulated keystore delete failure for $key');
    }
    await inner.write(key, value);
  }

  @override
  Future<void> deleteAll() => inner.deleteAll();
}

class _FakePushGateway extends PushGateway {
  _FakePushGateway(this.token);
  final PushToken token;
  @override
  Future<PushToken?> getToken() async => token;
  @override
  Stream<PushToken> get onTokenRefresh => const Stream.empty();
  @override
  Stream<void> get onInboxSignal => const Stream.empty();
}

class _ClosingDelayDb implements Database {
  _ClosingDelayDb(this._inner, this.closeGate, {this.onCloseStart});
  final Database _inner;
  final Completer<void> closeGate;
  final void Function()? onCloseStart;

  @override
  Future<void> close() async {
    onCloseStart?.call();
    await closeGate.future;
    await _inner.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      Function.apply(_dispatch, [invocation]);

  dynamic _dispatch(Invocation invocation) {
    // Forward all other Database calls directly to _inner.
    throw UnsupportedError('Use explicit delegation for ${invocation.memberName}');
  }

  @override
  String get path => _inner.path;
  @override
  bool get isOpen => _inner.isOpen;
  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) =>
      _inner.execute(sql, arguments);
  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) =>
      _inner.rawInsert(sql, arguments);
  @override
  Future<int> insert(String table, Map<String, Object?> values,
          {String? nullColumnHack, ConflictAlgorithm? conflictAlgorithm}) =>
      _inner.insert(table, values,
          nullColumnHack: nullColumnHack, conflictAlgorithm: conflictAlgorithm);
  @override
  Future<List<Map<String, Object?>>> query(String table,
          {bool? distinct,
          List<String>? columns,
          String? where,
          List<Object?>? whereArgs,
          String? groupBy,
          String? having,
          String? orderBy,
          int? limit,
          int? offset}) =>
      _inner.query(table,
          distinct: distinct,
          columns: columns,
          where: where,
          whereArgs: whereArgs,
          groupBy: groupBy,
          having: having,
          orderBy: orderBy,
          limit: limit,
          offset: offset);
  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql,
          [List<Object?>? arguments]) =>
      _inner.rawQuery(sql, arguments);
  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) =>
      _inner.rawUpdate(sql, arguments);
  @override
  Future<int> update(String table, Map<String, Object?> values,
          {String? where,
          List<Object?>? whereArgs,
          ConflictAlgorithm? conflictAlgorithm}) =>
      _inner.update(table, values,
          where: where,
          whereArgs: whereArgs,
          conflictAlgorithm: conflictAlgorithm);
  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) =>
      _inner.rawDelete(sql, arguments);
  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) =>
      _inner.delete(table, where: where, whereArgs: whereArgs);
  @override
  Batch batch() => _inner.batch();
  @override
  Future<T> transaction<T>(Future<T> Function(Transaction txn) action,
          {bool? exclusive}) =>
      _inner.transaction(action, exclusive: exclusive);
  @override
  // ignore: deprecated_member_use
  Future<T> devInvokeMethod<T>(String method, [Object? arguments]) =>
      // ignore: deprecated_member_use
      _inner.devInvokeMethod(method, arguments);
  @override
  // ignore: deprecated_member_use
  Future<T> devInvokeSqlMethod<T>(String method, String sql,
          [List<Object?>? arguments]) =>
      // ignore: deprecated_member_use
      _inner.devInvokeSqlMethod(method, sql, arguments);
  @override
  Future<QueryCursor> rawQueryCursor(String sql, List<Object?>? arguments,
          {int? bufferSize}) =>
      _inner.rawQueryCursor(sql, arguments, bufferSize: bufferSize);
  @override
  Future<QueryCursor> queryCursor(String table,
          {bool? distinct,
          List<String>? columns,
          String? where,
          List<Object?>? whereArgs,
          String? groupBy,
          String? having,
          String? orderBy,
          int? limit,
          int? offset,
          int? bufferSize}) =>
      _inner.queryCursor(table,
          distinct: distinct,
          columns: columns,
          where: where,
          whereArgs: whereArgs,
          groupBy: groupBy,
          having: having,
          orderBy: orderBy,
          limit: limit,
          offset: offset,
          bufferSize: bufferSize);
  @override
  Database get database => _inner.database;
}

class _FakeSocket implements WebSocketChannel {
  final _in = StreamController<dynamic>();
  final _out = StreamController<dynamic>();

  @override
  Future<void> get ready => Future<void>.value();
  @override
  int? get closeCode => null;
  @override
  String? get closeReason => null;
  @override
  String? get protocol => null;
  @override
  Stream<dynamic> get stream => _in.stream;
  @override
  WebSocketSink get sink => _Sink(_out.sink, _in);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Sink implements WebSocketSink {
  _Sink(this._out, this._in);
  final StreamSink<dynamic> _out;
  final StreamController<dynamic> _in;

  @override
  void add(dynamic data) => _out.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _out.addError(error, stackTrace);
  @override
  Future<dynamic> addStream(Stream<dynamic> stream) => _out.addStream(stream);
  @override
  Future<dynamic> close([int? closeCode, String? closeReason]) async {
    await _out.close();
    if (!_in.isClosed) await _in.close();
  }

  @override
  Future<dynamic> get done => _out.done;
}

void main() {
  late Directory tmp;
  late MemoryStore kv;
  late _MultiAccountServer server;
  late _MultiPasskeys passkeys;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('per_account_storage_test');
    kv = MemoryStore();
    server = _MultiAccountServer();
    passkeys = _MultiPasskeys();
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } on FileSystemException {
      // Already gone.
    }
  });

  ProviderContainer makeContainer({
    KeyValueStore? store,
    DbOpener? dbOpener,
    MessengerShutdown? shutdown,
    bool liveEvents = false,
    SocketConnector? socketConnector,
    void Function(String kind, Future<void> work)? onSync,
  }) {
    final c = ProviderContainer(overrides: [
      keyValueStoreProvider.overrideWithValue(store ?? kv),
      httpClientProvider.overrideWithValue(server.client),
      passkeyGatewayProvider.overrideWithValue(passkeys),
      dbOpenerProvider.overrideWithValue(dbOpener ?? ffiOpener),
      dbDirectoryProvider.overrideWithValue(tmp.path),
      liveEventsProvider.overrideWithValue(liveEvents),
      appLifecycleProvider.overrideWith(ManualLifecycle.new),
      if (shutdown != null)
        messengerShutdownProvider.overrideWithValue(shutdown),
      if (socketConnector != null)
        socketConnectorProvider.overrideWithValue(socketConnector),
      if (onSync != null) syncObserverProvider.overrideWithValue(onSync),
    ]);
    addTearDown(c.dispose);
    return c;
  }

  Future<AuthState> waitFor(ProviderContainer c, AuthStage stage) {
    final done = Completer<AuthState>();
    final sub = c.listen<AuthState>(authProvider, (_, next) {
      if (next.stage == stage && !next.busy && !done.isCompleted) {
        done.complete(next);
      }
    }, fireImmediately: true);
    return done.future
        .timeout(const Duration(seconds: 10))
        .whenComplete(sub.close);
  }

  group('per-account switching and storage', () {
    test('A -> signOut -> signUp B -> signOut -> A returns ready with same '
        'device, keys, history, and outbox (and same for B)', () async {
      final handleA = _b64u([0xFA, 0xFB, 0xFC, 0x01, 0x02]);
      final handleB = _b64u([0xFA, 0xFB, 0xFC, 0x03, 0x04]);

      final c = makeContainer();
      await waitFor(c, AuthStage.signedOut);
      final auth = c.read(authProvider.notifier);

      // Register A.
      server
        ..nextRegisterUserId = 'uA'
        ..nextRegisterHandle = handleA;
      await auth.createAccount('rt-A', 'Alice');
      final readyA1 = await waitFor(c, AuthStage.ready);
      expect(readyA1.userId, 'uA');
      final deviceA = readyA1.deviceId!;
      final keyA = (await DeviceKeyStore(kv, 'uA').active())!.identityPublicKey;

      // Seed A's chat history and pending outbox entry.
      final mA1 = (await c.read(messengerProvider.future))!;
      await mA1.repo.upsertContact({
        'user_id': 'peer1',
        'display_name': 'Peer',
        'devices': [],
      });
      await mA1.repo.write((w) async {
        await mA1.repo.ensureDirect(w, 'peer1');
        await mA1.repo.saveOutgoing(
          w,
          ChatMessage(
            id: 'msg-A-1',
            conversationId: Conversation.directId('peer1'),
            outgoing: true,
            body: 'hello from A',
            sentAt: DateTime.utc(2026, 12, 25, 10),
            status: MessageStatus.pending,
          ),
        );
        await w.t.insert('outbox', {
          'client_message_id': 'cmid-A-1',
          'message_id': 'msg-A-1',
          'peer': 'peer1',
          'device_id': 'dev-peer1',
          'ciphertext': Uint8List.fromList([1, 2, 3]),
          'created_at': DateTime.utc(2026, 12, 25, 10).millisecondsSinceEpoch,
          'silent': 0,
        });
      });

      // Sign out A, register B.
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);

      server
        ..nextRegisterUserId = 'uB'
        ..nextRegisterHandle = handleB;
      await auth.createAccount('rt-B', 'Bob');
      final readyB1 = await waitFor(c, AuthStage.ready);
      expect(readyB1.userId, 'uB');
      final deviceB = readyB1.deviceId!;
      expect(deviceB, isNot(deviceA));
      final keyB = (await DeviceKeyStore(kv, 'uB').active())!.identityPublicKey;
      expect(keyB, isNot(keyA));

      // Sign out B, sign back into A.
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);

      final devicesCallsBefore = server.bodies('/v1/devices').length;
      final replaceCallsBefore = server.bodies('/v1/devices/replace').length;

      passkeys.nextLoginHandle = handleA;
      await auth.signIn();
      final readyA2 = await waitFor(c, AuthStage.ready);
      expect(readyA2.userId, 'uA');
      expect(readyA2.deviceId, deviceA);
      expect(server.bodies('/v1/devices').length, devicesCallsBefore);
      expect(server.bodies('/v1/devices/replace').length, replaceCallsBefore);
      expect((await DeviceKeyStore(kv, 'uA').active())!.identityPublicKey,
          keyA);

      // A's history and outbox are intact.
      final mA2 = (await c.read(messengerProvider.future))!;
      expect((await mA2.repo.message('msg-A-1'))?.body, 'hello from A');
      expect((await mA2.repo.outbox()).map((e) => e.messageId), ['msg-A-1']);

      // Sign out A, sign back into B -> also ready immediately with B's device.
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);

      passkeys.nextLoginHandle = handleB;
      await auth.signIn();
      final readyB2 = await waitFor(c, AuthStage.ready);
      expect(readyB2.userId, 'uB');
      expect(readyB2.deviceId, deviceB);
      expect(server.bodies('/v1/devices').length, devicesCallsBefore);
      expect(server.bodies('/v1/devices/replace').length, replaceCallsBefore);
      expect((await DeviceKeyStore(kv, 'uB').active())!.identityPublicKey,
          keyB);
    });

    test('A -> signOut -> signIn existing B (replaceDevice) -> signOut -> A '
        'keeps A device and keys untouched', () async {
      final handleA = _b64u([0x10, 0x20, 0x30]);
      final handleB = _b64u([0x40, 0x50, 0x60]);
      // B already exists on the server with another phone.
      server.handleToUser[canonicalUserHandle(handleB)!] = 'uB';
      server.devices['uB'] =
          (id: 'dev-B-other', secret: 'sec-other', identityKey: 'k-other');

      final c = makeContainer();
      await waitFor(c, AuthStage.signedOut);
      final auth = c.read(authProvider.notifier);

      // Register A.
      server
        ..nextRegisterUserId = 'uA'
        ..nextRegisterHandle = handleA;
      await auth.createAccount('rt-A', 'Alice');
      final readyA1 = await waitFor(c, AuthStage.ready);
      final deviceA = readyA1.deviceId!;

      // Sign out A, sign into existing B -> deviceConflict -> replaceDevice.
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);

      passkeys.nextLoginHandle = handleB;
      await auth.signIn();
      await waitFor(c, AuthStage.deviceConflict);
      await auth.replaceDevice();
      final readyB = await waitFor(c, AuthStage.ready);
      expect(readyB.userId, 'uB');
      final deviceB = readyB.deviceId!;

      // Sign out B, sign back into A -> immediately ready, no /devices call.
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);
      final devicesBefore = server.bodies('/v1/devices').length;
      final replaceBefore = server.bodies('/v1/devices/replace').length;

      passkeys.nextLoginHandle = handleA;
      await auth.signIn();
      final readyA2 = await waitFor(c, AuthStage.ready);
      expect(readyA2.userId, 'uA');
      expect(readyA2.deviceId, deviceA);
      expect(server.bodies('/v1/devices').length, devicesBefore);
      expect(server.bodies('/v1/devices/replace').length, replaceBefore);

      // And B's credentials are also intact.
      expect((await AuthStore(kv).loadDevice('uB'))?.deviceId, deviceB);
    });

    test('pending keys of A after failed device setup are not used for B and '
        'are reused when returning to A', () async {
      final handleA = _b64u([0xAA, 0xBB, 0xCC]);
      final handleB = _b64u([0xDD, 0xEE, 0xFF]);

      final c = makeContainer();
      await waitFor(c, AuthStage.signedOut);
      final auth = c.read(authProvider.notifier);

      // A registers, /v1/devices fails -> pending keys stay for A.
      server
        ..nextRegisterUserId = 'uA'
        ..nextRegisterHandle = handleA
        ..failNextDeviceRegister = true;
      await auth.createAccount('rt-A', 'Alice');
      await waitFor(c, AuthStage.deviceSetup);

      final pendingAKey =
          server.bodies('/v1/devices').last['identity_key'] as String;
      expect(await kv.read(DeviceKeyStore.pendingKeyFor('uA')), isNotNull);

      // Sign out A, register B -> B generates and uses its OWN keys.
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);

      server
        ..nextRegisterUserId = 'uB'
        ..nextRegisterHandle = handleB;
      await auth.createAccount('rt-B', 'Bob');
      await waitFor(c, AuthStage.ready);
      final usedForB =
          server.bodies('/v1/devices').last['identity_key'] as String;
      expect(usedForB, isNot(pendingAKey));
      expect(await kv.read(DeviceKeyStore.pendingKeyFor('uA')), isNotNull);

      // Sign out B, return to A -> A reuses its original pending keys!
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);

      passkeys.nextLoginHandle = handleA;
      await auth.signIn();
      await waitFor(c, AuthStage.ready);
      final reusedForA =
          server.bodies('/v1/devices').last['identity_key'] as String;
      expect(reusedForA, pendingAKey);
      expect(await kv.read(DeviceKeyStore.pendingKeyFor('uA')), isNull);
    });

    test('device_already_bound clears only the current account device',
        () async {
      final store = AuthStore(kv);
      await store.saveDevice(const DeviceCredentials('uA', 'dev-A', 'sec-A'));
      await store.saveDevice(const DeviceCredentials('uB', 'dev-B', 'sec-B'));
      final keysA = DeviceKeyStore(kv, 'uA');
      await keysA.activate(await keysA.pendingOrGenerate());
      // uB has a session without local active keys so _start enters _setupDevice.
      await store.saveSession(SessionTokens(
        accessToken: 'acc-uB-1',
        accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        refreshToken: 'ref-uB-1',
        refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
        userId: 'uB',
        deviceId: 'dev-B',
      ));
      server.failNextDeviceAlreadyBound = true;

      final c = makeContainer();
      await waitFor(c, AuthStage.signedOut);

      expect(await store.loadDevice('uB'), isNull);
      expect((await store.loadDevice('uA'))?.deviceId, 'dev-A');
    });
  });

  group('userHandle matching and encoding', () {
    test('selects binding by raw bytes across base64url/standard/padded '
        'encodings; unknown handle sends no credentials', () async {
      // Bytes that produce '+' and '/' in standard base64 and '=' padding.
      final rawBytesA = Uint8List.fromList([0xFB, 0xFF, 0xBF, 0x3E, 0x7F]);
      final rawBytesB = Uint8List.fromList([0x01, 0x02, 0x03, 0x04, 0x05]);
      final unpaddedB64uA = base64Url.encode(rawBytesA).replaceAll('=', '');
      final paddedStdB64A = base64.encode(rawBytesA);
      final paddedB64uA = base64Url.encode(rawBytesA);
      expect(paddedStdB64A, contains('+'));
      expect(paddedStdB64A, contains('/'));
      expect(paddedStdB64A, endsWith('='));
      expect(paddedStdB64A, isNot(unpaddedB64uA));

      final store = AuthStore(kv);
      await store.saveDevice(const DeviceCredentials('uA', 'dev-A', 'sec-A'));
      await store.saveDevice(const DeviceCredentials('uB', 'dev-B', 'sec-B'));
      final kA = DeviceKeyStore(kv, 'uA');
      await kA.activate(await kA.pendingOrGenerate());
      final kB = DeviceKeyStore(kv, 'uB');
      await kB.activate(await kB.pendingOrGenerate());
      await store.savePasskeyHandle(unpaddedB64uA, 'uA');
      await store.savePasskeyHandle(_b64u(rawBytesB), 'uB');

      server.handleToUser[canonicalUserHandle(unpaddedB64uA)!] = 'uA';
      server.handleToUser[canonicalUserHandle(_b64u(rawBytesB))!] = 'uB';
      server.devices['uA'] = (id: 'dev-A', secret: 'sec-A', identityKey: 'kA');
      server.devices['uB'] = (id: 'dev-B', secret: 'sec-B', identityKey: 'kB');

      final c = makeContainer();
      await waitFor(c, AuthStage.signedOut);
      final auth = c.read(authProvider.notifier);

      // Login with standard base64 + padding -> matches uA by bytes.
      passkeys.nextLoginHandle = paddedStdB64A;
      await auth.signIn();
      expect((await waitFor(c, AuthStage.ready)).deviceId, 'dev-A');
      var finish = server.bodies('/v1/passkeys/login/finish').last;
      expect(finish['device_id'], 'dev-A');
      expect(finish['device_secret'], 'sec-A');

      // Login with padded base64url -> also matches uA.
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);
      passkeys.nextLoginHandle = paddedB64uA;
      await auth.signIn();
      expect((await waitFor(c, AuthStage.ready)).deviceId, 'dev-A');

      // Login with unknown handle (known to server as uC, unknown locally):
      // sends NO device credentials (never guesses uA or uB!).
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);
      final handleC = _b64u([0x99, 0x88, 0x77, 0x66]);
      server.handleToUser[canonicalUserHandle(handleC)!] = 'uC';
      passkeys.nextLoginHandle = handleC;
      await auth.signIn();
      await waitFor(c, AuthStage.ready);
      finish = server.bodies('/v1/passkeys/login/finish').last;
      expect(finish.containsKey('device_id'), isFalse);
      expect(finish.containsKey('device_secret'), isFalse);
      // After successful login, handleC -> uC is now remembered.
      expect(await store.findUserIdByPasskeyHandle(handleC), 'uC');
    });

    test('server returning device_id: null despite local binding opens '
        'deviceConflict as before', () async {
      final handleA = _b64u([0x11, 0x22, 0x33]);
      final store = AuthStore(kv);
      await store.saveDevice(const DeviceCredentials('uA', 'dev-A', 'sec-A'));
      await store.savePasskeyHandle(handleA, 'uA');
      final kA = DeviceKeyStore(kv, 'uA');
      await kA.activate(await kA.pendingOrGenerate());
      server.handleToUser[canonicalUserHandle(handleA)!] = 'uA';
      server.devices['uA'] = (id: 'dev-A', secret: 'sec-A', identityKey: 'kA');
      server.forceLoginUnbound = true;

      final c = makeContainer();
      await waitFor(c, AuthStage.signedOut);
      passkeys.nextLoginHandle = handleA;
      await c.read(authProvider.notifier).signIn();
      await waitFor(c, AuthStage.deviceConflict);
    });
  });

  group('re-authentication with wrong account passkey', () {
    test('replaceDevice with another account passkey does not send its device '
        'credentials, logs out extra session, keeps current session, and sets '
        'WrongAccountPasskeyException', () async {
      final handleA = _b64u([0xA1, 0xA2, 0xA3]);
      final handleB = _b64u([0xB1, 0xB2, 0xB3]);
      final store = AuthStore(kv);
      // B is bound on this phone with known handle and device credentials.
      await store.saveDevice(const DeviceCredentials('uB', 'dev-B', 'sec-B'));
      await store.savePasskeyHandle(handleB, 'uB');
      final kB = DeviceKeyStore(kv, 'uB');
      await kB.activate(await kB.pendingOrGenerate());

      server.handleToUser[canonicalUserHandle(handleA)!] = 'uA';
      server.handleToUser[canonicalUserHandle(handleB)!] = 'uB';
      server.devices['uA'] =
          (id: 'dev-A-old', secret: 'sec-old', identityKey: 'kA-old');
      server.devices['uB'] = (id: 'dev-B', secret: 'sec-B', identityKey: 'kB');
      server.replaceNeedsFreshAuth = true;

      final c = makeContainer();
      await waitFor(c, AuthStage.signedOut);
      final auth = c.read(authProvider.notifier);

      // Sign into A -> deviceConflict.
      passkeys.nextLoginHandle = handleA;
      await auth.signIn();
      await waitFor(c, AuthStage.deviceConflict);
      final beforeSession = c.read(apiClientProvider).tokens;

      // User confirms replace -> fresh_auth_required -> picks B's passkey!
      passkeys.nextLoginHandle = handleB;
      await auth.replaceDevice();

      final st = c.read(authProvider);
      expect(st.stage, AuthStage.deviceConflict);
      expect(st.userId, 'uA');
      expect(st.error, isA<WrongAccountPasskeyException>());
      // Current session for A is untouched.
      expect(c.read(apiClientProvider).tokens, same(beforeSession));
      // B's device credentials were NOT sent on login/finish.
      final loginFinish = server.bodies('/v1/passkeys/login/finish').last;
      expect(loginFinish.containsKey('device_id'), isFalse);
      expect(loginFinish.containsKey('device_secret'), isFalse);
      // Extra session for B was logged out on the server.
      expect(server.loggedOutTokens, [startsWith('acc-uB-')]);
      // /v1/devices/replace was NOT retried for B.
      expect(server.bodies('/v1/devices/replace'), hasLength(1));
    });

    test('deleteAccount with another account passkey does not send its device '
        'credentials and throws WrongAccountPasskeyException', () async {
      final handleA = _b64u([0xC1, 0xC2, 0xC3]);
      final handleB = _b64u([0xD1, 0xD2, 0xD3]);
      final store = AuthStore(kv);
      await store.saveDevice(const DeviceCredentials('uA', 'dev-A', 'sec-A'));
      await store.saveDevice(const DeviceCredentials('uB', 'dev-B', 'sec-B'));
      await store.savePasskeyHandle(handleA, 'uA');
      await store.savePasskeyHandle(handleB, 'uB');
      final kA = DeviceKeyStore(kv, 'uA');
      await kA.activate(await kA.pendingOrGenerate());
      final kB = DeviceKeyStore(kv, 'uB');
      await kB.activate(await kB.pendingOrGenerate());

      server.handleToUser[canonicalUserHandle(handleA)!] = 'uA';
      server.handleToUser[canonicalUserHandle(handleB)!] = 'uB';
      server.devices['uA'] = (id: 'dev-A', secret: 'sec-A', identityKey: 'kA');
      server.devices['uB'] = (id: 'dev-B', secret: 'sec-B', identityKey: 'kB');

      final c = makeContainer();
      await waitFor(c, AuthStage.signedOut);
      final auth = c.read(authProvider.notifier);

      passkeys.nextLoginHandle = handleA;
      await auth.signIn();
      await waitFor(c, AuthStage.ready);
      final beforeSession = c.read(apiClientProvider).tokens;

      // Pick B's passkey during A's delete confirmation.
      passkeys.nextLoginHandle = handleB;
      await expectLater(
        auth.deleteAccount(),
        throwsA(isA<WrongAccountPasskeyException>()),
      );

      final loginFinish = server.bodies('/v1/passkeys/login/finish').last;
      expect(loginFinish.containsKey('device_id'), isFalse);
      expect(loginFinish.containsKey('device_secret'), isFalse);
      expect(server.loggedOutTokens, [startsWith('acc-uB-')]);
      expect(server.bodies('/v1/me/delete'), isEmpty);
      expect(c.read(apiClientProvider).tokens, same(beforeSession));
      expect(c.read(authProvider).stage, AuthStage.ready);
      expect(await store.loadDevice('uA'), isNotNull);
      expect(await store.loadDevice('uB'), isNotNull);
    });
  });

  group('account isolation on late requests, responses, and callbacks', () {
    test('late requests from A after switching to B never hit the network '
        '(prekeys, inbox, outbox, push, events) and preserve A queue/keys',
        () async {
      final partyA = Party('uA', 'dev-A', tmp.path);
      await partyA.init();
      addTearDown(partyA.close);

      final seenAuth = <String>[];
      final rootApi = ApiClient(
        baseUrl: 'https://api.example.test',
        httpClient: MockClient((req) async {
          seenAuth.add('${req.method} ${req.url.path} ${req.headers['Authorization']}');
          return http.Response('{}', 200);
        }),
        onTokens: (_) async {},
      );
      // Session currently belongs to B!
      rootApi.restore(SessionTokens(
        accessToken: 'tok-B',
        accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        refreshToken: 'ref-B',
        refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
        userId: 'uB',
        deviceId: 'dev-B',
      ));

      var sessionLostCalls = 0;
      Future<void> onLost() async => sessionLostCalls++;

      // Seed a pending outbox row and pending key upload for A.
      await partyA.repo.upsertContact({
        'user_id': 'peer1',
        'display_name': 'Peer',
        'devices': [],
      });
      await partyA.repo.write((w) async {
        await partyA.repo.ensureDirect(w, 'peer1');
        await partyA.repo.saveOutgoing(
          w,
          ChatMessage(
            id: 'm1',
            conversationId: Conversation.directId('peer1'),
            outgoing: true,
            body: 'queued',
            sentAt: DateTime.utc(2026, 12, 25),
            status: MessageStatus.pending,
          ),
        );
        await w.t.insert('outbox', {
          'client_message_id': 'cm1',
          'message_id': 'm1',
          'peer': 'peer1',
          'device_id': 'dev-peer1',
          'ciphertext': Uint8List.fromList([1, 2, 3]),
          'created_at': DateTime.utc(2026, 12, 25).millisecondsSinceEpoch,
          'silent': 0,
        });
      });
      await partyA.store.prepareKeyUpload(
          ecCount: 2, kemCount: 2, rotate: false, now: DateTime.utc(2026));
      expect(await partyA.store.pendingKeyUpload(), isNotNull);

      final accountApiA = rootApi.forAccount('uA');
      final prekeysA = PrekeyMaintainer(
        api: accountApiA,
        store: partyA.store,
        keys: DeviceKeyStore(partyA.kv, 'uA'),
        onSessionLost: onLost,
      );
      final messengerA = Messenger(
        api: accountApiA,
        repo: partyA.repo,
        store: partyA.store,
        userId: 'uA',
        deviceId: 'dev-A',
        onSessionLost: onLost,
        prekeys: prekeysA,
      );
      final pushA = PushManager(
        api: accountApiA,
        gateway: _FakePushGateway(const PushToken('fcm', 'tok-push')),
        onInboxSignal: () async {},
        onSessionLost: onLost,
      );
      var socketOpened = 0;
      final eventsA = EventChannel(
        api: accountApiA,
        onConnected: () async {},
        onEvent: (_, _) async {},
        onSessionRevoked: onLost,
        connect: (_, _) {
          socketOpened++;
          return _FakeSocket();
        },
      );

      // Run all A operations while B is signed in.
      await prekeysA.refresh();
      await expectLater(
          messengerA.syncBlocks(), throwsA(isA<SessionReplacedException>()));
      expect(await messengerA.fetchInbox(), 0);
      await messengerA.flushOutbox();
      await pushA.ensureRegistered();
      eventsA.start();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await eventsA.stop();

      // Zero requests hit the network with B's token!
      expect(seenAuth, isEmpty);
      expect(socketOpened, 0);
      expect(sessionLostCalls, 0);
      // A's outbox message is NOT failed, and pending key upload is preserved.
      expect((await partyA.repo.message('m1'))!.status, MessageStatus.pending);
      expect(await partyA.repo.outbox(), hasLength(1));
      expect(messengerA.outbox.retryScheduled, isFalse);
      expect(await partyA.store.pendingKeyUpload(), isNotNull);
    });

    test('late response to A in-flight publish/inbox/outbox after switching '
        'to B is rejected as SessionReplacedException and does not mutate state',
        () async {
      final partyA = Party('uA', 'dev-A', tmp.path);
      await partyA.init();
      addTearDown(partyA.close);

      final publishStarted = Completer<void>();
      final releasePublish = Completer<void>();
      final rootApi = ApiClient(
        baseUrl: 'https://api.example.test',
        httpClient: MockClient((req) async {
          if (req.url.path == '/v1/keys/publish') {
            publishStarted.complete();
            await releasePublish.future;
            return http.Response('{}', 200);
          }
          return http.Response('{}', 200);
        }),
        onTokens: (_) async {},
      );
      rootApi.restore(SessionTokens(
        accessToken: 'tok-A',
        accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        refreshToken: 'ref-A',
        refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
        userId: 'uA',
        deviceId: 'dev-A',
      ));

      await partyA.store.prepareKeyUpload(
          ecCount: 2, kemCount: 2, rotate: false, now: DateTime.utc(2026));

      final prekeysA = PrekeyMaintainer(
        api: rootApi.forAccount('uA'),
        store: partyA.store,
        keys: DeviceKeyStore(partyA.kv, 'uA'),
      );

      final run = prekeysA.refresh();
      await publishStarted.future;

      // Switch active session to B while A's publish is in flight.
      await rootApi.setSession(SessionTokens(
        accessToken: 'tok-B',
        accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        refreshToken: 'ref-B',
        refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
        userId: 'uB',
        deviceId: 'dev-B',
      ));

      // Now A's 200 OK arrives.
      releasePublish.complete();
      await run;

      // Treated as SessionReplacedException; pending batch was NOT cleared.
      expect(prekeysA.lastError, isA<SessionReplacedException>());
      expect(await partyA.store.pendingKeyUpload(), isNotNull);

      // Now test late 200 responses for in-flight inbox and outbox calls.
      final inboxStarted = Completer<void>();
      final releaseInbox = Completer<void>();
      final outboxStarted = Completer<void>();
      final releaseOutbox = Completer<void>();
      var ackCalls = 0;

      final rootApi2 = ApiClient(
        baseUrl: 'https://api.example.test',
        httpClient: MockClient((req) async {
          switch (req.url.path) {
            case '/v1/blocks':
              return http.Response('{"blocks":[]}', 200);
            case '/v1/inbox':
              inboxStarted.complete();
              await releaseInbox.future;
              return http.Response(
                jsonEncode({
                  'envelopes': [
                    {
                      'envelope_id': 'env-late-1',
                      'kind': 'unknown_kind',
                      'sender_user_id': 'peer1',
                    },
                  ],
                  'has_more': false,
                }),
                200,
              );
            case '/v1/inbox/ack':
              ackCalls++;
              return http.Response('{"acked":1}', 200);
            case '/v1/envelopes':
              outboxStarted.complete();
              await releaseOutbox.future;
              return http.Response('{"message_id":"m-late","status":"accepted"}', 201);
          }
          return http.Response('{}', 200);
        }),
        onTokens: (_) async {},
      );
      rootApi2.restore(SessionTokens(
        accessToken: 'tok-A2',
        accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        refreshToken: 'ref-A2',
        refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
        userId: 'uA',
        deviceId: 'dev-A',
      ));

      await partyA.repo.upsertContact({
        'user_id': 'peer1',
        'display_name': 'Peer',
        'devices': [],
      });
      await partyA.repo.write((w) async {
        await partyA.repo.ensureDirect(w, 'peer1');
        await partyA.repo.saveOutgoing(
          w,
          ChatMessage(
            id: 'm-late-out',
            conversationId: Conversation.directId('peer1'),
            outgoing: true,
            body: 'in flight',
            sentAt: DateTime.utc(2026, 12, 25),
            status: MessageStatus.pending,
          ),
        );
        await w.t.insert('outbox', {
          'client_message_id': 'cm-late-out',
          'message_id': 'm-late-out',
          'peer': 'peer1',
          'device_id': 'dev-peer1',
          'ciphertext': Uint8List.fromList([4, 5, 6]),
          'created_at': DateTime.utc(2026, 12, 25).millisecondsSinceEpoch,
          'silent': 0,
        });
      });

      final messengerA2 = Messenger(
        api: rootApi2.forAccount('uA'),
        repo: partyA.repo,
        store: partyA.store,
        userId: 'uA',
        deviceId: 'dev-A',
      );
      await messengerA2.syncBlocks();

      final inboxFuture = messengerA2.fetchInbox();
      final outboxFuture = messengerA2.flushOutbox();
      await inboxStarted.future;
      await outboxStarted.future;

      // Switch session to B while both A requests are in flight.
      await rootApi2.setSession(SessionTokens(
        accessToken: 'tok-B2',
        accessExpiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        refreshToken: 'ref-B2',
        refreshExpiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
        userId: 'uB',
        deviceId: 'dev-B',
      ));

      releaseInbox.complete();
      releaseOutbox.complete();

      await expectLater(inboxFuture, throwsA(isA<SessionReplacedException>()));
      await outboxFuture;

      // Late inbox response was NOT ACKed; late outbox row was NOT marked
      // failed and stays queued without spinning a retry timer.
      expect(ackCalls, 0);
      expect((await partyA.repo.message('m-late-out'))!.status,
          MessageStatus.pending);
      expect(await partyA.repo.outbox(), hasLength(1));
      expect(messengerA2.outbox.retryScheduled, isFalse);
    });

    test('late onSessionLost from closing messenger A does not sign out B '
        'or a newer session of A', () async {
      final handleA = _b64u([0x01, 0x0A]);
      final handleB = _b64u([0x02, 0x0B]);

      final c = makeContainer();
      await waitFor(c, AuthStage.signedOut);
      final auth = c.read(authProvider.notifier);

      server
        ..nextRegisterUserId = 'uA'
        ..nextRegisterHandle = handleA;
      await auth.createAccount('rt-A', 'Alice');
      await waitFor(c, AuthStage.ready);
      final sessA1 = c.read(apiClientProvider).tokens!.sessionId;

      // Switch to B.
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);
      server
        ..nextRegisterUserId = 'uB'
        ..nextRegisterHandle = handleB;
      await auth.createAccount('rt-B', 'Bob');
      await waitFor(c, AuthStage.ready);

      // Late onSessionLost from A must NOT affect B.
      await auth.onSessionLost(expectedUserId: 'uA', expectedSessionId: sessA1);
      expect(c.read(authProvider).stage, AuthStage.ready);
      expect(c.read(authProvider).userId, 'uB');

      // Switch back to A (new session sessA2).
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);
      passkeys.nextLoginHandle = handleA;
      await auth.signIn();
      await waitFor(c, AuthStage.ready);
      final sessA2 = c.read(apiClientProvider).tokens!.sessionId;
      expect(sessA2, isNot(sessA1));

      // Late onSessionLost from A's OLD session sessA1 must NOT sign out sessA2.
      await auth.onSessionLost(expectedUserId: 'uA', expectedSessionId: sessA1);
      expect(c.read(authProvider).stage, AuthStage.ready);
      expect(c.read(authProvider).userId, 'uA');

      // Matching session DOES sign out.
      await auth.onSessionLost(expectedUserId: 'uA', expectedSessionId: sessA2);
      expect(c.read(authProvider).stage, AuthStage.signedOut);
      expect(c.read(authProvider).signedOutReason, SignedOutReason.sessionEnded);
    });
  });

  group('rapid re-login (A -> signOut -> immediately A)', () {
    test('new messenger waits for previous DB of the same account to close '
        'before reopening', () async {
      final handleA = _b64u([0x77, 0x88, 0x99]);
      final closeStarted = Completer<void>();
      final allowClose = Completer<void>();
      var opens = 0;

      Future<Database> opener(
        String path,
        String password, {
        required int version,
        required OnDatabaseCreateFn onCreate,
        OnDatabaseVersionChangeFn? onUpgrade,
        OnDatabaseVersionChangeFn? onDowngrade,
      }) async {
        opens++;
        final db = await ffiOpener(
          path,
          password,
          version: version,
          onCreate: onCreate,
          onUpgrade: onUpgrade,
          onDowngrade: onDowngrade,
        );
        if (opens == 1) {
          return _ClosingDelayDb(db, allowClose, onCloseStart: () {
            if (!closeStarted.isCompleted) closeStarted.complete();
          });
        }
        return db;
      }

      final c = makeContainer(dbOpener: opener);
      await waitFor(c, AuthStage.signedOut);
      final auth = c.read(authProvider.notifier);

      server
        ..nextRegisterUserId = 'uA'
        ..nextRegisterHandle = handleA;
      await auth.createAccount('rt-A', 'Alice');
      await waitFor(c, AuthStage.ready);
      expect(await c.read(messengerProvider.future), isNotNull);
      expect(opens, 1);

      // Sign out -> dispose begins closing DB #1, blocked on allowClose.
      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);
      await closeStarted.future;

      // Immediately sign back into A while DB #1 is still closing.
      passkeys.nextLoginHandle = handleA;
      await auth.signIn();
      await waitFor(c, AuthStage.ready);

      final m2Future = c.read(messengerProvider.future);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // DB #2 has NOT been opened yet!
      expect(opens, 1);

      // Release DB #1 close -> DB #2 opens cleanly.
      allowClose.complete();
      final m2 = await m2Future;
      expect(m2, isNotNull);
      expect(opens, 2);
    });

    test('waitForClose timeout prevents sign-in from hanging forever if old '
        'close stalls', () async {
      final handleA = _b64u([0x66, 0x55, 0x44]);
      final neverCloses = Completer<void>();
      var opens = 0;

      Future<Database> opener(
        String path,
        String password, {
        required int version,
        required OnDatabaseCreateFn onCreate,
        OnDatabaseVersionChangeFn? onUpgrade,
        OnDatabaseVersionChangeFn? onDowngrade,
      }) async {
        opens++;
        final db = await ffiOpener(
          path,
          password,
          version: version,
          onCreate: onCreate,
          onUpgrade: onUpgrade,
          onDowngrade: onDowngrade,
        );
        if (opens == 1) return _ClosingDelayDb(db, neverCloses);
        return db;
      }

      final c = makeContainer(
        dbOpener: opener,
        shutdown:
            MessengerShutdown(waitTimeout: const Duration(milliseconds: 80)),
      );
      await waitFor(c, AuthStage.signedOut);
      final auth = c.read(authProvider.notifier);

      server
        ..nextRegisterUserId = 'uA'
        ..nextRegisterHandle = handleA;
      await auth.createAccount('rt-A', 'Alice');
      await waitFor(c, AuthStage.ready);
      expect(await c.read(messengerProvider.future), isNotNull);

      await auth.signOut();
      await waitFor(c, AuthStage.signedOut);

      passkeys.nextLoginHandle = handleA;
      await auth.signIn();
      await waitFor(c, AuthStage.ready);

      final m2 = await c
          .read(messengerProvider.future)
          .timeout(const Duration(seconds: 5));
      expect(m2, isNotNull);
      expect(opens, 2);
      // Clean up DB #1 before tearDown deletes tmp.
      neverCloses.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
  });

  group('legacy shared key cleanup', () {
    test('deletes legacy auth.device, e2ee.keys.active, e2ee.keys.pending on '
        'startup while preserving per-account keys, and retries after error',
        () async {
      final flaky = _FlakyStore(kv);
      await kv.write('auth.device', '{"user_id":"old"}');
      await kv.write('e2ee.keys.active', '{"old":true}');
      await kv.write('e2ee.keys.pending', '{"old":true}');
      await AuthStore(kv)
          .saveDevice(const DeviceCredentials('uA', 'dev-A', 'sec-A'));
      final kA = DeviceKeyStore(kv, 'uA');
      await kA.activate(await kA.pendingOrGenerate());

      // First launch: deleting e2ee.keys.active fails, app still starts.
      flaky.failDeleteKeys.add('e2ee.keys.active');
      final c1 = makeContainer(store: flaky);
      await waitFor(c1, AuthStage.signedOut);
      expect(await kv.read('auth.device'), isNull);
      expect(await kv.read('e2ee.keys.pending'), isNull);
      expect(await kv.read('e2ee.keys.active'), isNotNull);
      // Per-account keys untouched.
      expect(await AuthStore(kv).loadDevice('uA'), isNotNull);
      expect(await kA.active(), isNotNull);

      // Second launch: error gone, remaining legacy key is deleted.
      flaky.failDeleteKeys.clear();
      final c2 = makeContainer(store: flaky);
      await waitFor(c2, AuthStage.signedOut);
      expect(await kv.read('e2ee.keys.active'), isNull);
      expect(await AuthStore(kv).loadDevice('uA'), isNotNull);
      expect(await kA.active(), isNotNull);
    });
  });
}
