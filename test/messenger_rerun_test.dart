import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';

import 'support/messages.dart';
import 'support/signal_party.dart';

ApiClient _api(String user, Future<http.Response> Function(http.Request) h) =>
    ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: MockClient(h),
      onTokens: (_) async {},
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: user,
        deviceId: 'dev-$user',
      ));

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status);

/// Waits until [check] holds (polling), or fails after a few seconds.
Future<void> eventually(FutureOr<bool> Function() check) async {
  for (var i = 0; i < 200; i++) {
    if (await check()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('condition not met');
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 100));

/// Ф-21: work that arrives while sending or receiving is busy is not lost.
void main() {
  late Directory tmp;
  late Party alice, bob;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('messenger_rerun_test');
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

  group('outbox', () {
    late List<Map<String, dynamic>> sent;
    late Completer<void>? gate;
    late int posts;
    late Messenger m;

    setUp(() {
      sent = [];
      gate = null;
      posts = 0;
      m = Messenger(
        api: _api('alice', (req) async {
          switch (req.url.path) {
            case '/v1/keys/claim':
              return _json(bob.claimResponse());
            case '/v1/envelopes':
              posts++;
              final g = gate;
              if (g != null) {
                gate = null;
                await g.future;
              }
              sent.add(jsonDecode(req.body) as Map<String, dynamic>);
              return _json({
                'message_id': 'msg-${sent.length}',
                'accepted_at': DateTime.now().toUtc().toIso8601String(),
                'status': 'accepted',
                'envelopes': [
                  {'device_id': bob.deviceId, 'envelope_id': 'env-${sent.length}'}
                ],
              }, 201);
          }
          return _json({'error': {'code': 'not_found'}}, 404);
        }),
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
      );
    });

    tearDown(() => m.dispose());

    test('a message queued during a send goes out without another event',
        () async {
      final release = gate = Completer<void>();
      final first = await m.sendText(bob.userId, 'one');
      await eventually(() => posts == 1); // the run read the outbox and is busy
      final second = await m.sendText(bob.userId, 'two');
      release.complete();
      // Nobody calls flushOutbox again: the run itself picks up "two".
      await eventually(() async =>
          (await alice.repo.message(second))!.status == MessageStatus.sent);
      expect((await alice.repo.message(first))!.status, MessageStatus.sent);
      expect(sent, hasLength(2));
      expect(await alice.repo.outbox(), isEmpty);
    });

    test('dispose during a send stops the run', () async {
      final release = gate = Completer<void>();
      await m.sendText(bob.userId, 'one');
      await eventually(() => posts == 1);
      final second = await m.sendText(bob.userId, 'two');
      m.dispose();
      release.complete();
      await settle();
      expect(posts, 1);
      expect((await alice.repo.message(second))!.status, MessageStatus.pending);
    });
  });

  group('inbox', () {
    late List<Map<String, dynamic>> server;
    late List<String> acked;
    late int gets;
    late Completer<void>? gate;
    late List<int> failGets;
    late Messenger m;

    Future<Map<String, dynamic>> envelope(String id, String text) async => {
          'envelope_id': id,
          'kind': 'direct',
          'sender_user_id': alice.userId,
          'sender_device_id': alice.deviceId,
          'version': 2,
          'ciphertext': base64Encode(await alice.encryptFor(
              bob,
              jsonEncode({
                'v': 1,
                'type': 'text',
                'id': 'msg-$id',
                'body': text,
                'ts': DateTime.now().millisecondsSinceEpoch,
              }))),
          'accepted_at': DateTime.now().toUtc().toIso8601String(),
        };

    setUp(() {
      server = [];
      acked = [];
      gets = 0;
      gate = null;
      failGets = [];
      m = Messenger(
        api: _api('bob', (req) async {
          if (req.url.path == '/v1/blocks') {
            return http.Response('{"blocks":[]}', 200);
          }
          if (req.url.path == '/v1/inbox') {
            final n = ++gets;
            // The page as of the moment the request reached the server.
            final page = server.where((e) => !acked.contains(e['envelope_id'])).toList();
            final g = gate;
            if (g != null) {
              gate = null;
              await g.future;
            }
            if (failGets.contains(n)) {
              return _json({'error': {'code': 'internal', 'message': 'x'}}, 500);
            }
            return _json({'envelopes': page, 'has_more': false});
          }
          if (req.url.path == '/v1/inbox/ack') {
            acked.addAll(((jsonDecode(req.body) as Map)['envelope_ids'] as List)
                .cast<String>());
            return _json({'acked': acked.length});
          }
          return _json({'error': {'code': 'not_found'}}, 404);
        }),
        repo: bob.repo,
        store: bob.store,
        userId: bob.userId,
        deviceId: bob.deviceId,
      );
    });

    tearDown(() => m.dispose());

    test('an inbox signal during a fetch makes a second pass that stores the '
        'envelope that arrived after the first request', () async {
      server.add(await envelope('e1', 'one'));
      final release = gate = Completer<void>();
      final first = m.fetchInbox();
      await eventually(() => gets == 1);
      server.add(await envelope('e2', 'two')); // after the page was taken
      final signal = m.fetchInbox(); // the WebSocket signal for e2
      release.complete();
      // Every caller of the run gets the total of all passes.
      expect(await first, 2);
      expect(await signal, 2);
      expect(gets, 2);
      expect(acked, ['e1', 'e2']);
      expect((await bob.repo.message('msg-e2'))!.body, 'two');
    });

    test('two calls during one pass give one extra pass, none without calls',
        () async {
      server.add(await envelope('e1', 'one'));
      final release = gate = Completer<void>();
      final first = m.fetchInbox();
      await eventually(() => gets == 1);
      final a = m.fetchInbox();
      final b = m.fetchInbox();
      release.complete();
      await Future.wait([first, a, b]);
      await settle();
      expect(gets, 2);

      // A run without calls during it: one pass only.
      expect(await m.fetchInbox(), 0);
      await settle();
      expect(gets, 3);
    });

    test('an error in the second pass reaches the waiting caller, no spin',
        () async {
      server.add(await envelope('e1', 'one'));
      failGets.add(2);
      final release = gate = Completer<void>();
      final first = m.fetchInbox();
      await eventually(() => gets == 1);
      final signal = m.fetchInbox();
      release.complete();
      await expectLater(first,
          throwsA(isA<ApiException>().having((e) => e.code, 'code', 'internal')));
      await expectLater(signal, throwsA(isA<ApiException>()));
      await settle();
      expect(gets, 2);
      // The first pass's message was stored and ACKed before the error.
      expect(acked, ['e1']);
      expect(await bob.repo.message('msg-e1'), isNotNull);
    });

    test('dispose during a fetch stops the run', () async {
      server.add(await envelope('e1', 'one'));
      final release = gate = Completer<void>();
      final first = m.fetchInbox();
      await eventually(() => gets == 1);
      unawaited(m.fetchInbox());
      m.dispose();
      release.complete();
      await first;
      await settle();
      expect(gets, 1);
    });
  });

  test('markRead during markRead repeats once for the new messages', () async {
    // Bob has an unread message from Alice; the receipt's key claim is slow.
    final release = Completer<void>();
    var claims = 0;
    final sent = <Map<String, dynamic>>[];
    final m = Messenger(
      api: _api('bob', (req) async {
        switch (req.url.path) {
          case '/v1/keys/claim':
            if (++claims == 1) await release.future;
            return _json(alice.claimResponse());
          case '/v1/envelopes':
            sent.add(jsonDecode(req.body) as Map<String, dynamic>);
            return _json({
              'message_id': 'm',
              'accepted_at': DateTime.now().toUtc().toIso8601String(),
              'status': 'accepted',
              'envelopes': [
                {'device_id': alice.deviceId, 'envelope_id': 'env-${sent.length}'}
              ],
            }, 201);
        }
        return _json({'error': {'code': 'not_found'}}, 404);
      }),
      repo: bob.repo,
      store: bob.store,
      userId: bob.userId,
      deviceId: bob.deviceId,
    );
    addTearDown(m.dispose);
    Future<void> incoming(String id) =>
        addMessage(bob.repo, peer: alice.userId, id: id);

    await incoming('in-1');
    final first = m.markRead(alice.userId);
    await eventually(() => claims == 1);
    await incoming('in-2'); // arrived while the first receipt was in progress
    final second = m.markRead(alice.userId);
    release.complete();
    await Future.wait([first, second]);
    expect(await bob.repo.unreadIncomingIds('direct:${alice.userId}'), isEmpty);
    await eventually(() => sent.length == 2); // one receipt per pass
  });
}
