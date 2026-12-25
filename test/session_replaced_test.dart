import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/l10n/strings_en.dart';
import 'package:messenger/l10n/strings_ru.dart';
import 'package:messenger/ui/error_text.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'support/signal_party.dart';

SessionTokens _tokens(String id, String userId, String deviceId) =>
    SessionTokens(
      accessToken: 'access-$id',
      accessExpiresAt: DateTime.utc(2030),
      refreshToken: 'refresh-$id',
      refreshExpiresAt: DateTime.utc(2030),
      userId: userId,
      deviceId: deviceId,
      sessionId: 'sess-$id',
    );

http.Response _json(int status, Object body) => http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json'},
    );

http.Response _err(int status, String code) => _json(status, {
      'error': {'code': code, 'message': code},
    });

void main() {
  late Directory tmp;
  late Party alice, bob;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('session_replaced_test');
    alice = Party('alice', 'dev-alice', tmp.path);
    bob = Party('bob', 'dev-bob', tmp.path);
    await alice.init();
    await bob.init();
    await alice.addContact(bob);
  });

  tearDown(() async {
    await alice.close();
    await bob.close();
    await tmp.delete(recursive: true);
  });

  test('session_revoked arriving after setSession(null) keeps outbox row, '
      'does not mark message failed, does not schedule retries, and does not '
      'terminate a new session', () async {
    final sendEntered = Completer<void>();
    final releaseSend = Completer<void>();
    var sessionLostCalls = 0;

    late final ApiClient api;
    api = ApiClient(
      baseUrl: 'http://test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        if (req.url.path == '/v1/keys/claim') {
          return _json(200, bob.claimResponse());
        }
        if (req.url.path == '/v1/envelopes') {
          sendEntered.complete();
          await releaseSend.future;
          return _err(401, 'session_revoked');
        }
        return _err(404, 'not_found');
      }),
    )..restore(_tokens('1', alice.userId, alice.deviceId));

    final m = Messenger(
      api: api,
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
      onSessionLost: () async => sessionLostCalls++,
    );
    addTearDown(m.dispose);

    final msgId = await m.sendText(bob.userId, 'hello before logout');
    await sendEntered.future;

    // Another request already closed the session while the outbox send was in
    // flight. Release the in-flight send without kicking a new flush.
    await api.setSession(null);
    releaseSend.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Outbox row must stay queued, message must NOT be marked failed, and
    // there must be no retry timer spinning without a session.
    expect(await alice.repo.outbox(), hasLength(1));
    expect((await alice.repo.message(msgId))!.status, MessageStatus.pending);
    expect(m.outbox.retryScheduled, isFalse);
    expect(sessionLostCalls, 0);
  });

  test('direct message retries automatically and succeeds once when session '
      'is replaced with a new session of the same account', () async {
    final sendEntered = Completer<void>();
    final releaseSend = Completer<void>();
    final deliveredAuth = <String?>[];
    var sessionLostCalls = 0;

    late final ApiClient api;
    api = ApiClient(
      baseUrl: 'http://test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        if (req.url.path == '/v1/keys/claim') {
          return _json(200, bob.claimResponse());
        }
        if (req.url.path == '/v1/envelopes') {
          if (req.headers['Authorization'] == 'Bearer access-1') {
            sendEntered.complete();
            await releaseSend.future;
            return _err(401, 'session_revoked');
          }
          deliveredAuth.add(req.headers['Authorization']);
          return _json(201, {
            'message_id': const Uuid().v4(),
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
            'status': 'accepted',
            'envelopes': [],
          });
        }
        return _err(404, 'not_found');
      }),
    )..restore(_tokens('1', alice.userId, alice.deviceId));

    final m = Messenger(
      api: api,
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
      onSessionLost: () async => sessionLostCalls++,
    );
    addTearDown(m.dispose);

    final msgId = await m.sendText(bob.userId, 'hello across sessions');
    await sendEntered.future;

    // Session replaced with a new session of the same account.
    await api.setSession(_tokens('2', alice.userId, alice.deviceId));
    releaseSend.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(sessionLostCalls, 0);
    expect((await alice.repo.message(msgId))!.status, MessageStatus.pending);
    expect(m.outbox.retryScheduled, isTrue);

    // Next flush sends with the new token exactly once.
    await m.flushOutbox();
    expect(deliveredAuth, ['Bearer access-2']);
    expect((await alice.repo.message(msgId))!.status, MessageStatus.sent);
    expect(await alice.repo.outbox(), isEmpty);
    expect(sessionLostCalls, 0);
  });

  test('group message is not marked failed on session replacement and sends '
      'with the new token', () async {
    const gid = 'grp-1';
    await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(w, {
          'group_id': gid,
          'version': 1,
          'owner_id': alice.userId,
          'closed': false,
          'my_role': 'owner',
          'my_joined_version': 0,
          'members': [
            {
              'user_id': alice.userId,
              'display_name': 'Alice',
              'role': 'owner',
              'joined_version': 0,
              'devices': [
                {
                  'device_id': alice.deviceId,
                  'identity_key': base64Encode(alice.keys.identityPublicKey),
                  'created_at': '2026-12-01T00:00:00Z',
                },
              ],
            },
          ],
        }, name: 'Solo'));

    final sendEntered = Completer<void>();
    final releaseSend = Completer<void>();
    final deliveredAuth = <String?>[];
    var sessionLostCalls = 0;

    late final ApiClient api;
    api = ApiClient(
      baseUrl: 'http://test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        if (req.url.path == '/v1/groups/$gid/messages') {
          if (req.headers['Authorization'] == 'Bearer access-1') {
            sendEntered.complete();
            await releaseSend.future;
            return _err(401, 'session_revoked');
          }
          deliveredAuth.add(req.headers['Authorization']);
          return _json(201, {
            'message_id': const Uuid().v4(),
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
            'undelivered_user_ids': [],
          });
        }
        return _err(404, 'not_found');
      }),
    )..restore(_tokens('1', alice.userId, alice.deviceId));

    final m = Messenger(
      api: api,
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
      onSessionLost: () async => sessionLostCalls++,
    );
    addTearDown(m.dispose);

    final msgId = await m.sendGroupText(gid, 'group msg');
    await sendEntered.future;

    await api.setSession(_tokens('2', alice.userId, alice.deviceId));
    releaseSend.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(sessionLostCalls, 0);
    expect((await alice.repo.message(msgId))!.status, MessageStatus.pending);
    expect(m.outbox.retryScheduled, isTrue);

    await m.flushOutbox();
    expect(deliveredAuth, ['Bearer access-2']);
    expect((await alice.repo.message(msgId))!.status, MessageStatus.sent);
  });

  test('unencrypted message during key claim stays pending on session '
      'replacement and sends with the new token', () async {
    final claimEntered = Completer<void>();
    final releaseClaim = Completer<void>();
    final deliveredAuth = <String?>[];
    var sessionLostCalls = 0;

    late final ApiClient api;
    api = ApiClient(
      baseUrl: 'http://test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        if (req.url.path == '/v1/keys/claim') {
          if (req.headers['Authorization'] == 'Bearer access-1') {
            claimEntered.complete();
            await releaseClaim.future;
            return _err(401, 'session_revoked');
          }
          return _json(200, bob.claimResponse());
        }
        if (req.url.path == '/v1/envelopes') {
          deliveredAuth.add(req.headers['Authorization']);
          return _json(201, {
            'message_id': const Uuid().v4(),
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
            'status': 'accepted',
            'envelopes': [],
          });
        }
        return _err(404, 'not_found');
      }),
    )..restore(_tokens('1', alice.userId, alice.deviceId));

    final m = Messenger(
      api: api,
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
      onSessionLost: () async => sessionLostCalls++,
    );
    addTearDown(m.dispose);

    final sendFuture = m.sendText(bob.userId, 'first message');
    await claimEntered.future;

    await api.setSession(_tokens('2', alice.userId, alice.deviceId));
    releaseClaim.complete();
    final msgId = await sendFuture;

    expect(sessionLostCalls, 0);
    // Must stay pending (queued for automatic retry), NOT failed!
    expect((await alice.repo.message(msgId))!.status, MessageStatus.pending);

    await m.flushOutbox();
    expect(deliveredAuth, ['Bearer access-2']);
    expect((await alice.repo.message(msgId))!.status, MessageStatus.sent);
  });

  test('attachment upload is paused (not failed) on session replacement and '
      'completes with the new token', () async {
    final reserveEntered = Completer<void>();
    final releaseReserve = Completer<void>();
    final deliveredAuth = <String?>[];
    var sessionLostCalls = 0;

    final attStorage = await AttachmentStorage.open(
      userId: alice.userId,
      baseDirectory: tmp.path,
      cacheDirectory: p.join(tmp.path, 'cache'),
    );
    final srcFile = File(p.join(tmp.path, 'doc.txt'));
    await srcFile.writeAsString('secret file contents');

    late final ApiClient api;
    api = ApiClient(
      baseUrl: 'http://test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        if (req.url.path == '/v1/attachments/uploads') {
          if (req.headers['Authorization'] == 'Bearer access-1') {
            reserveEntered.complete();
            await releaseReserve.future;
            return _err(401, 'session_revoked');
          }
          return _json(201, {
            'upload_id': 'up-1',
            'upload_url': 'http://test/blob/up-1',
            'upload_headers': <String, String>{},
            'url_expires_at': DateTime.utc(2030).toIso8601String(),
            'upload_expires_at': DateTime.utc(2030).toIso8601String(),
          });
        }
        if (req.url.path == '/blob/up-1') {
          return http.Response('', 200);
        }
        if (req.url.path == '/v1/attachments/uploads/up-1/complete') {
          return _json(200, {
            'attachment_id': 'att-1',
            'expires_at': DateTime.utc(2030).toIso8601String(),
          });
        }
        if (req.url.path == '/v1/keys/claim') {
          return _json(200, bob.claimResponse());
        }
        if (req.url.path == '/v1/envelopes') {
          deliveredAuth.add(req.headers['Authorization']);
          return _json(201, {
            'message_id': const Uuid().v4(),
            'accepted_at': DateTime.now().toUtc().toIso8601String(),
            'status': 'accepted',
            'envelopes': [],
          });
        }
        return _err(404, 'not_found');
      }),
    )..restore(_tokens('1', alice.userId, alice.deviceId));

    final m = Messenger(
      api: api,
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
      attachmentStorage: attStorage,
      onSessionLost: () async => sessionLostCalls++,
    );
    addTearDown(m.dispose);

    final sendFuture = m.sendAttachment(
      bob.userId,
      sourcePath: srcFile.path,
      originalName: 'doc.txt',
      mime: 'text/plain',
      kind: AttachmentKind.file,
    );
    await reserveEntered.future;

    await api.setSession(_tokens('2', alice.userId, alice.deviceId));
    releaseReserve.complete();
    final msgId = await sendFuture;

    expect(sessionLostCalls, 0);
    final paused = (await alice.repo.message(msgId))!;
    expect(paused.status, MessageStatus.pending);
    expect(paused.attachment!.transferState, isNot(AttachmentTransferState.failed));
    expect(m.outbox.retryScheduled, isTrue);

    await m.flushOutbox();
    await m.waitForBackgroundUploads();
    expect(deliveredAuth, ['Bearer access-2']);
    expect((await alice.repo.message(msgId))!.status, MessageStatus.sent);
  });

  test('preparePending during flushOutbox after setSession(null) keeps '
      'unencrypted message pending without scheduling retries', () async {
    final claimEntered = Completer<void>();
    final releaseClaim = Completer<void>();
    var sessionLostCalls = 0;

    late final ApiClient api;
    api = ApiClient(
      baseUrl: 'http://test',
      onTokens: (_) async {},
      httpClient: MockClient((req) async {
        if (req.url.path == '/v1/keys/claim') {
          claimEntered.complete();
          await releaseClaim.future;
          return _err(401, 'session_revoked');
        }
        return _err(404, 'not_found');
      }),
    )..restore(_tokens('1', alice.userId, alice.deviceId));

    // Seed an unencrypted pending message directly so flushOutbox() enters
    // preparePending() -> /v1/keys/claim.
    const msgId = 'unenc-1';
    await alice.repo.storeOutgoing(ChatMessage(
      id: msgId,
      conversationId: Conversation.directId(bob.userId),
      outgoing: true,
      body: 'offline msg',
      sentAt: DateTime.now(),
      status: MessageStatus.pending,
    ));

    final m = Messenger(
      api: api,
      repo: alice.repo,
      store: alice.store,
      userId: alice.userId,
      deviceId: alice.deviceId,
      onSessionLost: () async => sessionLostCalls++,
    );
    addTearDown(m.dispose);

    final flush = m.flushOutbox();
    await claimEntered.future;
    await api.setSession(null);
    releaseClaim.complete();
    await flush;

    expect((await alice.repo.message(msgId))!.status, MessageStatus.pending);
    expect(m.outbox.retryScheduled, isFalse);
    expect(sessionLostCalls, 0);
  });

  test('errorText for session replacement never shows raw code', () {
    for (final err in [
      SessionReplacedException(hasSession: true),
      SessionReplacedException(hasSession: false),
    ]) {
      final en = errorText(const StringsEn(), err)!;
      final ru = errorText(const StringsRu(), err)!;
      expect(en, isNot(contains('session_replaced')));
      expect(ru, isNot(contains('session_replaced')));
    }
  });
}
