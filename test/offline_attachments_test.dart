import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/chat/transport/api_guard.dart';

import 'support/signal_party.dart';

/// Fake HTTP server supporting 1:1 envelopes, group messages, key claims, and
/// resumable attachment uploads (reserve / PUT / complete) with programmable
/// offline, 5xx, rate_limited, permanent error, and per-upload delay hooks.
class _FakeServer extends http.BaseClient {
  _FakeServer({
    required this.claimFor,
    DateTime Function()? clock,
  }) : _now = clock ?? DateTime.now;

  Map<String, dynamic> Function(String userId) claimFor;
  final DateTime Function() _now;

  bool offline = false;
  bool failPutWithNetwork = false;
  bool failCompleteWithNetwork = false;
  int? failCompleteWithStatus;
  String? failCompleteWithCode;
  int? failPutWithStatus;
  int? failReserveWithStatus;
  String? failReserveWithCode;
  int? failClaimWithStatus;
  String? failClaimWithCode;
  int? Function(int attempt)? failClaimSequence;
  String? Function(int attempt)? failClaimCodeSequence;

  /// Optional per-PUT gate: called with uploadId (and 1-based put index).
  Future<void> Function(String uploadId, int putIndex)? onBeforePut;

  /// If true, PUT hangs before reading the request body (simulates silent TCP
  /// blackhole during streaming). Cleared by completing [hangPutRelease].
  bool hangPutBeforeRead = false;
  Completer<void>? hangPutRelease;
  void Function()? onPutHung;

  /// Optional observer invoked at the start of every PUT request (e.g. to
  /// inspect [http.Abortable.abortTrigger]).
  void Function(http.BaseRequest request, int putIndex)? onPutRequest;

  /// Optional override for the PUT response body stream (e.g. to simulate a
  /// stalled response body drain).
  Stream<List<int>> Function(int putIndex)? putResponseBodyFor;

  /// Optional per-reserve gate: called with 1-based reserve index.
  Future<void> Function(int reserveIndex)? onBeforeReserve;

  int reserveCalls = 0;
  int putCalls = 0;
  int completeCalls = 0;
  int claimCalls = 0;

  final List<Map<String, dynamic>> sentDirect = [];
  final List<Map<String, dynamic>> sentGroup = [];
  final Map<String, _UploadSlot> _uploads = {};
  int _seq = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (offline) throw const SocketException('simulated offline');
    final path = request.url.path;
    final method = request.method;

    if (method == 'POST' && path == '/v1/attachments/uploads') {
      final idx = ++reserveCalls;
      if (onBeforeReserve != null) {
        await onBeforeReserve!(idx);
      }
      if (failReserveWithStatus != null) {
        final code = failReserveWithCode ?? 'internal';
        return _json(failReserveWithStatus!, {
          'error': {'code': code, 'message': code},
        });
      }
      final body = await _readBody(request);
      final j = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      final id = 'up-${++_seq}';
      _uploads[id] = _UploadSlot(id, j['size'] as int);
      final now = _now().toUtc();
      return _json(201, {
        'upload_id': id,
        'upload_url': 'https://blob.test/put/$id',
        'upload_headers': {'x-test': '1'},
        'url_expires_at': now.add(const Duration(minutes: 15)).toIso8601String(),
        'upload_expires_at': now.add(const Duration(hours: 1)).toIso8601String(),
      });
    }

    if (method == 'PUT' && path.startsWith('/put/')) {
      final uploadId = path.substring('/put/'.length);
      final putIndex = ++putCalls;
      onPutRequest?.call(request, putIndex);
      if (hangPutBeforeRead) {
        onPutHung?.call();
        await (hangPutRelease ?? Completer<void>()).future;
      }
      final body = await _readBody(request);
      if (onBeforePut != null) {
        await onBeforePut!(uploadId, putIndex);
      }
      if (failPutWithNetwork) {
        throw const SocketException('mid-upload network drop');
      }
      if (failPutWithStatus != null) {
        return http.StreamedResponse(
            const Stream.empty(), failPutWithStatus!);
      }
      final slot = _uploads[uploadId];
      if (slot == null) {
        return http.StreamedResponse(const Stream.empty(), 410);
      }
      slot.bytes = body;
      final respBody =
          putResponseBodyFor?.call(putIndex) ?? const Stream<List<int>>.empty();
      return http.StreamedResponse(respBody, 200);
    }

    if (method == 'POST' &&
        path.startsWith('/v1/attachments/uploads/') &&
        path.endsWith('/url')) {
      final uploadId = path
          .substring('/v1/attachments/uploads/'.length)
          .replaceAll('/url', '');
      final slot = _uploads[uploadId];
      if (slot == null) {
        return _json(404, {
          'error': {'code': 'upload_not_found', 'message': 'not found'},
        });
      }
      final now = _now().toUtc();
      return _json(200, {
        'upload_id': uploadId,
        'upload_url': 'https://blob.test/put/$uploadId',
        'upload_headers': {'x-test': '1'},
        'url_expires_at': now.add(const Duration(minutes: 15)).toIso8601String(),
        'upload_expires_at': now.add(const Duration(hours: 1)).toIso8601String(),
      });
    }

    if (method == 'POST' &&
        path.startsWith('/v1/attachments/uploads/') &&
        path.endsWith('/complete')) {
      final uploadId = path
          .substring('/v1/attachments/uploads/'.length)
          .replaceAll('/complete', '');
      completeCalls++;
      final slot = _uploads[uploadId];
      if (slot == null) {
        return _json(404, {
          'error': {'code': 'upload_not_found', 'message': 'not found'},
        });
      }
      slot.attachmentId ??= 'att-${++_seq}';
      slot.expiresAt ??= _now().toUtc().add(const Duration(days: 30));
      if (failCompleteWithNetwork) {
        throw const SocketException('lost complete response');
      }
      if (failCompleteWithStatus != null) {
        final code = failCompleteWithCode ?? 'internal';
        return _json(failCompleteWithStatus!, {
          'error': {'code': code, 'message': code},
        });
      }
      if (failCompleteWithCode != null) {
        return _json(409, {
          'error': {
            'code': failCompleteWithCode,
            'message': failCompleteWithCode,
          },
        });
      }
      return _json(200, {
        'attachment_id': slot.attachmentId,
        'expires_at': slot.expiresAt!.toIso8601String(),
      });
    }

    if (method == 'POST' && path == '/v1/keys/claim') {
      claimCalls++;
      if (failClaimSequence != null) {
        final st = failClaimSequence!(claimCalls);
        if (st != null) {
          final code = failClaimCodeSequence?.call(claimCalls) ?? 'internal';
          return _json(st, {
            'error': {'code': code, 'message': code},
          });
        }
      }
      if (failClaimWithStatus != null) {
        final code = failClaimWithCode ?? 'internal';
        return _json(failClaimWithStatus!, {
          'error': {'code': code, 'message': code},
        });
      }
      final body = await _readBody(request);
      final j = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      return _json(200, claimFor(j['user_id'] as String));
    }

    if (method == 'POST' && path == '/v1/envelopes') {
      final body = await _readBody(request);
      final j = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      sentDirect.add(j);
      return _json(201, {
        'message_id': 'env-${sentDirect.length}',
        'accepted_at': _now().toUtc().toIso8601String(),
        'status': 'accepted',
        'envelopes': [],
      });
    }

    if (method == 'POST' &&
        path.startsWith('/v1/groups/') &&
        path.endsWith('/messages')) {
      final body = await _readBody(request);
      final j = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      sentGroup.add(j);
      return _json(201, {
        'message_id': 'gmsg-${sentGroup.length}',
        'accepted_at': _now().toUtc().toIso8601String(),
        'undelivered_user_ids': [],
      });
    }

    return _json(404, {
      'error': {'code': 'not_found', 'message': 'not found: $method $path'},
    });
  }

  Future<Uint8List> _readBody(http.BaseRequest req) async {
    final bytes = <int>[];
    await for (final chunk in req.finalize()) {
      bytes.addAll(chunk);
    }
    return Uint8List.fromList(bytes);
  }

  http.StreamedResponse _json(int status, Object body) => http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))),
        status,
        headers: {'content-type': 'application/json'},
      );
}

class _UploadSlot {
  _UploadSlot(this.id, this.size);
  final String id;
  final int size;
  Uint8List? bytes;
  String? attachmentId;
  DateTime? expiresAt;
}

// Wall-clock expiry, not the tests' fake clock: ApiClient here runs on DateTime.now,
// so tokens dated from a fixed fake "now" expire for real once that day passes.
SessionTokens _tokens(String userId, String deviceId) =>
    SessionTokens(
      accessToken: 'tok',
      accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
      refreshToken: 'ref',
      refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
      userId: userId,
      deviceId: deviceId,
    );

Future<File> _writeFile(Directory dir, String name, String content) async {
  final f = File('${dir.path}/$name');
  await f.writeAsString(content);
  return f;
}

Future<void> _seedGroup(Party alice, Party bob, String groupId) async {
  await alice.repo.write((w) => alice.repo.upsertGroupSnapshot(
        w,
        {
          'group_id': groupId,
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
                }
              ],
            },
            {
              'user_id': bob.userId,
              'display_name': 'Bob',
              'role': 'member',
              'joined_version': 1,
              'devices': [
                {
                  'device_id': bob.deviceId,
                  'identity_key': base64Encode(bob.keys.identityPublicKey),
                }
              ],
            },
          ],
        },
        name: 'Team',
      ));
}

Future<List<Map<String, dynamic>>> _decryptDirectAll(
  Party bob,
  Party alice,
  List<Map<String, dynamic>> sentDirect,
) async {
  final out = <Map<String, dynamic>>[];
  for (final env in sentDirect) {
    final msg = (env['messages'] as List).single as Map<String, dynamic>;
    final plain = await bob.decryptFrom(
        alice, base64Decode(msg['ciphertext'] as String));
    out.add(jsonDecode(plain) as Map<String, dynamic>);
  }
  return out;
}

Future<List<Map<String, dynamic>>> _decryptGroupAll(
  Party bob,
  Party alice,
  List<Map<String, dynamic>> sentDirect,
  List<Map<String, dynamic>> sentGroup,
) async {
  late String distId;
  for (final env in sentDirect) {
    final msg = (env['messages'] as List).single as Map<String, dynamic>;
    final plain = jsonDecode(await bob.decryptFrom(
        alice, base64Decode(msg['ciphertext'] as String))) as Map;
    if (plain['type'] == 'skdm') {
      distId = plain['distribution_id'] as String;
      final skdmBytes = base64Decode(plain['skdm'] as String);
      await bob.store.unit<void>((u) => u.processSenderKeyDistribution(
          alice.deviceId, distId, Uint8List.fromList(skdmBytes)));
    }
  }
  final out = <Map<String, dynamic>>[];
  for (final g in sentGroup) {
    final ct = base64Decode(g['ciphertext'] as String);
    final plain = await bob.store.unit<Uint8List>(
        (u) => u.decryptGroup(alice.deviceId, distId, ct));
    out.add(jsonDecode(utf8.decode(plain)) as Map<String, dynamic>);
  }
  return out;
}

void main() {
  group('F-34: offline attachments in 1:1 chats', () {
    late Directory tmp;
    late Party alice, bob;
    late DateTime now;
    late _FakeServer server;
    late AttachmentStorage storage;
    late Messenger m;

    Messenger buildMessenger() {
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server,
        onTokens: (_) async {},
      )..restore(_tokens('alice', 'dev-a'));
      return Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
        attachmentStorage: storage,
        clock: () => now,
      );
    }

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('f34_direct_');
      now = DateTime(2026, 12, 18, 12, 0, 0);
      alice = Party('alice', 'dev-a', '${tmp.path}/alice');
      bob = Party('bob', 'dev-b', '${tmp.path}/bob');
      await alice.init();
      await bob.init();
      await alice.addContact(bob);
      await bob.addContact(alice);
      storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/att',
        cacheDirectory: '${tmp.path}/cache',
      );
      server = _FakeServer(claimFor: (_) => bob.claimResponse(), clock: () => now);
      m = buildMessenger();
    });

    tearDown(() async {
      m.dispose();
      await alice.close();
      await bob.close();
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('offline attachment queues as pending without throwing, then uploads and sends on flush',
        () async {
      final src = await _writeFile(tmp, 'photo.jpg', 'fake-photo-bytes');
      server.offline = true;

      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'photo.jpg',
        mime: 'image/jpeg',
        kind: AttachmentKind.file,
        caption: 'offline pic',
      );

      final msg = (await alice.repo.message(attId))!;
      expect(msg.status, MessageStatus.pending);
      expect(msg.attachment!.transferState, AttachmentTransferState.uploading);
      expect(await alice.repo.outbox(), isEmpty);

      // Network returns -> flush uploads in background, encrypts, and sends.
      server.offline = false;
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      expect((await alice.repo.attachment(attId))!.transferState,
          AttachmentTransferState.done);
      expect(server.sentDirect, hasLength(1));
      final payloads = await _decryptDirectAll(bob, alice, server.sentDirect);
      expect(payloads.single['type'], 'file');
      expect(payloads.single['caption'], 'offline pic');
    });

    test('offline attachment followed by text preserves strict order when network returns',
        () async {
      // Establish a 1:1 session first (matches the manual test scenario).
      await m.sendText('bob', 'warmup');
      await m.flushOutbox();
      server.sentDirect.clear();

      final src = await _writeFile(tmp, 'pic.bin', 'image-payload');
      server.offline = true;

      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'pic.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendText('bob', 'after photo');

      expect((await alice.repo.message(attId))!.status, MessageStatus.pending);
      expect((await alice.repo.message(textId))!.status, MessageStatus.pending);
      expect(await alice.repo.outbox(), isEmpty);

      server.offline = false;
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      expect(server.sentDirect, hasLength(2));

      // Verify order: file FIRST, text SECOND.
      expect(server.sentDirect[0]['attachment_ids'], isNotEmpty);
      expect(server.sentDirect[1]['attachment_ids'], isNull);
    });

    test('offline attachment survives app restart between queueing and upload',
        () async {
      final src = await _writeFile(tmp, 'restart.bin', 'persisted-bytes');
      server.offline = true;

      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'restart.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      expect((await alice.repo.message(attId))!.status, MessageStatus.pending);

      // Simulate app restart with a fresh Messenger on the same DB + storage.
      m.dispose();
      server.offline = false;
      m = buildMessenger();
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      expect(server.sentDirect, hasLength(1));
    });

    test('mid-upload drop resumes without re-reserving or re-PUTting',
        () async {
      final src = await _writeFile(tmp, 'resume.bin', 'resume-payload');

      // 1) Reserve succeeds, PUT drops -> stays pending with saved upload_id.
      server.failPutWithNetwork = true;
      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'resume.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await m.flushOutbox();
      await m.attachments!.waitForActiveUploads();
      final afterPutDrop = (await alice.repo.message(attId))!;
      expect(afterPutDrop.status, MessageStatus.pending);
      expect(afterPutDrop.attachment!.transferState,
          AttachmentTransferState.uploading);
      final savedUploadId = afterPutDrop.attachment!.uploadId!;
      expect(server.reserveCalls, 1);

      // 2) PUT recovers, /complete drops -> transferState stays `uploaded` with
      //    `complete_pending`, still using the same upload_id (no 2nd reserve).
      server.failPutWithNetwork = false;
      server.failCompleteWithNetwork = true;
      final putsBeforeRetry = server.putCalls;
      await m.flushOutbox();
      await m.attachments!.waitForActiveUploads();
      final afterCompleteDrop = (await alice.repo.message(attId))!;
      expect(afterCompleteDrop.status, MessageStatus.pending);
      expect(afterCompleteDrop.attachment!.transferState,
          AttachmentTransferState.uploaded);
      expect(afterCompleteDrop.attachment!.errorCode, 'complete_pending');
      expect(server.reserveCalls, 1);
      expect(server.putCalls, putsBeforeRetry + 1);
      expect(server.completeCalls, greaterThanOrEqualTo(1));

      // 3) /complete recovers -> calls /complete ONLY (no new reserve, no new PUT).
      server.failCompleteWithNetwork = false;
      final putsBeforeFinal = server.putCalls;
      final completesBeforeFinal = server.completeCalls;
      await m.flushOutbox();
      await m.waitForBackgroundUploads();
      final done = (await alice.repo.message(attId))!;
      expect(done.status, MessageStatus.sent);
      expect(done.attachment!.uploadId, savedUploadId);
      expect(server.reserveCalls, 1);
      expect(server.putCalls, putsBeforeFinal);
      expect(server.completeCalls, completesBeforeFinal + 1);
    });

    test('cancelling offline attachment prevents sending when online and unblocks following text',
        () async {
      final src = await _writeFile(tmp, 'cancel.bin', 'cancel-me');
      server.offline = true;

      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'cancel.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendText('bob', 'still send me');

      expect(await m.cancelAttachmentUpload(attId), isTrue);
      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.attachment(attId))!.transferState,
          AttachmentTransferState.cancelled);

      server.offline = false;
      await m.flushOutbox();

      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      expect(server.sentDirect, hasLength(1));
      final payloads = await _decryptDirectAll(bob, alice, server.sentDirect);
      expect(payloads.single['type'], 'text');
      expect(payloads.single['body'], 'still send me');
    });

    test('permanent upload error (quota_exceeded) marks attachment failed and lets following text send',
        () async {
      final src = await _writeFile(tmp, 'quota.bin', 'too-much');
      server.offline = true;

      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'quota.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendText('bob', 'after quota error');

      server.offline = false;
      server.failReserveWithStatus = 507;
      server.failReserveWithCode = 'quota_exceeded';
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.attachment(attId))!.transferState,
          AttachmentTransferState.failed);
      expect((await alice.repo.attachment(attId))!.errorCode, 'quota_exceeded');
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      expect(server.sentDirect, hasLength(1));
    });

    test('two consecutive 1:1 attachments keep strict seq order even when second uploads faster',
        () async {
      final src1 = await _writeFile(tmp, 'first.bin', 'first-slow');
      final src2 = await _writeFile(tmp, 'second.bin', 'second-fast');

      final firstPutStarted = Completer<void>();
      final firstPutGate = Completer<void>();
      server.onBeforePut = (uploadId, putIndex) async {
        if (putIndex == 1) {
          firstPutStarted.complete();
          await firstPutGate.future;
        }
      };

      final f1 = m.sendAttachment(
        'bob',
        sourcePath: src1.path,
        originalName: 'first.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
        caption: 'first',
      );
      await firstPutStarted.future;

      // Second attachment finishes uploading while first is still blocked.
      final id2 = await m.sendAttachment(
        'bob',
        sourcePath: src2.path,
        originalName: 'second.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
        caption: 'second',
      );
      // Second MUST NOT overtake first in outbox!
      expect((await alice.repo.message(id2))!.status, MessageStatus.pending);
      expect(await alice.repo.outbox(), isEmpty);
      expect(server.sentDirect, isEmpty);

      // Unblock first -> both send in strict seq order: first, then second.
      firstPutGate.complete();
      final id1 = await f1;
      await m.flushOutbox();

      expect((await alice.repo.message(id1))!.status, MessageStatus.sent);
      expect((await alice.repo.message(id2))!.status, MessageStatus.sent);
      final payloads = await _decryptDirectAll(bob, alice, server.sentDirect);
      expect(payloads.map((p) => p['caption']).toList(), ['first', 'second']);
    });

    test('permanent failure of in-flight upload automatically flushes text queued behind it',
        () async {
      final src = await _writeFile(tmp, 'inflight_413.bin', 'too-large');
      final putStarted = Completer<void>();
      final putGate = Completer<void>();
      server.onBeforePut = (_, _) async {
        putStarted.complete();
        await putGate.future;
      };
      server.failPutWithStatus = 413;

      final attFuture = m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'inflight_413.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await putStarted.future;

      // Queue text while upload is in flight -> waits in pending, no retry timer.
      final textId = await m.sendText('bob', 'behind failed upload');
      await m.flushOutbox();
      expect((await alice.repo.message(textId))!.status, MessageStatus.pending);
      expect(m.outbox.retryScheduled, isFalse);

      // In-flight upload fails permanently with 413 -> Messenger kicks outbox
      // in finally so textId sends automatically without manual flushOutbox().
      putGate.complete();
      await expectLater(attFuture, throwsA(isA<ApiException>()));

      // Wait briefly for the kicked outbox flush to finish.
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while ((await alice.repo.message(textId))!.status != MessageStatus.sent) {
        if (DateTime.now().isAfter(deadline)) {
          fail('text queued behind failed in-flight upload stayed pending');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(server.sentDirect, hasLength(1));
    });
  });

  group('F-34: offline attachments in groups', () {
    late Directory tmp;
    late Party alice, bob;
    late DateTime now;
    late _FakeServer server;
    late AttachmentStorage storage;
    late Messenger m;
    const gid = 'g-f34';

    Messenger buildMessenger() {
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server,
        onTokens: (_) async {},
      )..restore(_tokens('alice', 'dev-a'));
      return Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
        attachmentStorage: storage,
        clock: () => now,
      );
    }

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('f34_group_');
      now = DateTime(2026, 12, 18, 12, 0, 0);
      alice = Party('alice', 'dev-a', '${tmp.path}/alice');
      bob = Party('bob', 'dev-b', '${tmp.path}/bob');
      await alice.init();
      await bob.init();
      await alice.addContact(bob);
      await bob.addContact(alice);
      await _seedGroup(alice, bob, gid);
      storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/att',
        cacheDirectory: '${tmp.path}/cache',
      );
      server = _FakeServer(claimFor: (_) => bob.claimResponse(), clock: () => now);
      m = buildMessenger();
    });

    tearDown(() async {
      m.dispose();
      await alice.close();
      await bob.close();
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('offline group attachment + text preserve order, survive restart, and decrypt cleanly',
        () async {
      final src = await _writeFile(tmp, 'gpic.bin', 'group-photo');
      server.offline = true;

      final attId = await m.sendGroupAttachment(
        gid,
        sourcePath: src.path,
        originalName: 'gpic.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
        caption: 'group pic',
      );
      final textId = await m.sendGroupText(gid, 'group text after pic');

      expect((await alice.repo.message(attId))!.status, MessageStatus.pending);
      expect((await alice.repo.message(textId))!.status, MessageStatus.pending);
      expect(await alice.repo.outbox(), isEmpty);

      // Restart before network returns.
      m.dispose();
      server.offline = false;
      m = buildMessenger();
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      final payloads = await _decryptGroupAll(
          bob, alice, server.sentDirect, server.sentGroup);
      expect(payloads.map((p) => p['type']).toList(),
          ['group_file', 'group_text']);
      expect(payloads[0]['caption'], 'group pic');
      expect(payloads[1]['body'], 'group text after pic');
    });

    test('cancelling offline group attachment prevents sending and lets following text send',
        () async {
      final src = await _writeFile(tmp, 'gcancel.bin', 'cancel-me');
      server.offline = true;

      final attId = await m.sendGroupAttachment(
        gid,
        sourcePath: src.path,
        originalName: 'gcancel.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendGroupText(gid, 'after cancel');

      expect(await m.cancelAttachmentUpload(attId), isTrue);
      server.offline = false;
      await m.flushOutbox();

      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      final payloads = await _decryptGroupAll(
          bob, alice, server.sentDirect, server.sentGroup);
      expect(payloads.map((p) => p['type']).toList(), ['group_text']);
    });

    test('permanent group upload error (attachment_too_large) marks failed and unblocks following text',
        () async {
      final src = await _writeFile(tmp, 'gbig.bin', 'too-large');
      server.offline = true;

      final attId = await m.sendGroupAttachment(
        gid,
        sourcePath: src.path,
        originalName: 'gbig.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendGroupText(gid, 'after 413');

      server.offline = false;
      server.failReserveWithStatus = 413;
      server.failReserveWithCode = 'attachment_too_large';
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      final payloads = await _decryptGroupAll(
          bob, alice, server.sentDirect, server.sentGroup);
      expect(payloads.map((p) => p['type']).toList(), ['group_text']);
    });

    test('two consecutive group attachments keep strict seq order when second uploads faster (F-34 2.1)',
        () async {
      final src1 = await _writeFile(tmp, 'g1.bin', 'slow-group-att');
      final src2 = await _writeFile(tmp, 'g2.bin', 'fast-group-att');

      final firstPutStarted = Completer<void>();
      final firstPutGate = Completer<void>();
      server.onBeforePut = (uploadId, putIndex) async {
        if (putIndex == 1) {
          firstPutStarted.complete();
          await firstPutGate.future;
        }
      };

      final f1 = m.sendGroupAttachment(
        gid,
        sourcePath: src1.path,
        originalName: 'g1.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
        caption: 'first-group',
      );
      await firstPutStarted.future;

      final id2 = await m.sendGroupAttachment(
        gid,
        sourcePath: src2.path,
        originalName: 'g2.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
        caption: 'second-group',
      );
      expect((await alice.repo.message(id2))!.status, MessageStatus.pending);
      expect(server.sentGroup, isEmpty);

      firstPutGate.complete();
      final id1 = await f1;
      await m.flushOutbox();

      expect((await alice.repo.message(id1))!.status, MessageStatus.sent);
      expect((await alice.repo.message(id2))!.status, MessageStatus.sent);
      final payloads = await _decryptGroupAll(
          bob, alice, server.sentDirect, server.sentGroup);
      expect(payloads.map((p) => p['caption']).toList(),
          ['first-group', 'second-group']);
    });
  });

  group('F-34: F-33 review minor fixes (2.2, 2.3, 2.4)', () {
    late Directory tmp;
    late Party alice, bob;
    late DateTime now;
    late _FakeServer server;
    late AttachmentStorage storage;
    late Messenger m;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('f34_minor_');
      now = DateTime(2026, 12, 18, 12, 0, 0);
      alice = Party('alice', 'dev-a', '${tmp.path}/alice');
      bob = Party('bob', 'dev-b', '${tmp.path}/bob');
      await alice.init();
      await bob.init();
      await alice.addContact(bob);
      await bob.addContact(alice);
      storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/att',
        cacheDirectory: '${tmp.path}/cache',
      );
      server = _FakeServer(claimFor: (_) => bob.claimResponse(), clock: () => now);
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server,
        onTokens: (_) async {},
      )..restore(_tokens('alice', 'dev-a'));
      m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
        attachmentStorage: storage,
        clock: () => now,
      );
    });

    tearDown(() async {
      m.dispose();
      await alice.close();
      await bob.close();
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('2.2: successful sendGroupText and finishGroupAttachmentSend clear group rate-limit backoff',
        () async {
      const gid = 'g-backoff';
      await _seedGroup(alice, bob, gid);

      // Trigger rate_limited on group send -> sets per-group backoff.
      server.failClaimWithStatus = 429;
      server.failClaimWithCode = 'rate_limited';
      final firstId = await m.sendGroupText(gid, 'rate limited');
      expect((await alice.repo.message(firstId))!.status, MessageStatus.pending);

      // Clear server error; do NOT advance clock (backoff window still active).
      server.failClaimWithStatus = null;
      server.failClaimWithCode = null;
      // preparePending alone respects backoff and defers.
      expect(await m.groups.preparePending(gid), isTrue);
      expect((await alice.repo.message(firstId))!.status, MessageStatus.pending);

      // Successful sendGroupText drains firstId + sends secondId and clears backoff.
      final secondId = await m.sendGroupText(gid, 'clears backoff');
      await m.flushOutbox();
      expect((await alice.repo.message(firstId))!.status, MessageStatus.sent);
      expect((await alice.repo.message(secondId))!.status, MessageStatus.sent);

      // Now simulate another rate_limited, then clear via finishGroupAttachmentSend.
      // Seed an offline pending message after invalidating sender key so claim runs.
      await alice.repo.write((w) => alice.repo.invalidateOwnSenderKey(w.t, gid));
      server.failClaimWithStatus = 429;
      server.failClaimWithCode = 'rate_limited';
      final thirdId = await m.sendGroupText(gid, 'rate limited 2');
      expect((await alice.repo.message(thirdId))!.status, MessageStatus.pending);

      server.failClaimWithStatus = null;
      server.failClaimWithCode = null;
      expect(await m.groups.preparePending(gid), isTrue);

      final src = await _writeFile(tmp, 'clear.bin', 'clears-group-backoff');
      final attId = await m.sendGroupAttachment(
        gid,
        sourcePath: src.path,
        originalName: 'clear.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await m.flushOutbox();
      expect((await alice.repo.message(thirdId))!.status, MessageStatus.sent);
      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);

      // Verify backoff is cleared: an immediately seeded pending message is
      // prepared without waiting for the old backoff timer.
      await alice.repo.storeOutgoing(ChatMessage(
        id: 'after-clear',
        conversationId: Conversation.groupConversationId(gid),
        outgoing: true,
        body: 'immediate',
        sentAt: now,
        status: MessageStatus.pending,
      ));
      expect(await m.groups.preparePending(gid), isFalse);
      await m.flushOutbox();
      expect(
          (await alice.repo.message('after-clear'))!.status, MessageStatus.sent);
    });

    test('2.3: permanent ApiException on old unreachable message marks it failed so following pending sends',
        () async {
      // Seed an old unreachable message followed by a pending message.
      await alice.repo.storeOutgoing(ChatMessage(
        id: 'old-unreachable',
        conversationId: Conversation.directId('bob'),
        outgoing: true,
        body: 'old',
        sentAt: now,
        status: MessageStatus.unreachable,
      ));
      await alice.repo.storeOutgoing(ChatMessage(
        id: 'new-pending',
        conversationId: Conversation.directId('bob'),
        outgoing: true,
        body: 'new',
        sentAt: now,
        status: MessageStatus.pending,
      ));

      // First claim (for old-unreachable) returns a permanent 403 error;
      // second claim (for new-pending) succeeds.
      server.failClaimSequence = (attempt) => attempt == 1 ? 403 : null;
      server.failClaimCodeSequence = (_) => 'not_a_contact';

      await m.flushOutbox();

      expect((await alice.repo.message('old-unreachable'))!.status,
          MessageStatus.failed);
      expect((await alice.repo.message('new-pending'))!.status,
          MessageStatus.sent);
      expect(server.sentDirect, hasLength(1));
    });

    test('2.4: S3 PUT 5xx (upload_failed) immediately marks failed without backoff',
        () async {
      final src = await _writeFile(tmp, 's3_503.bin', 'retry-me');
      server.failPutWithStatus = 503;

      await expectLater(
        m.sendAttachment(
          'bob',
          sourcePath: src.path,
          originalName: 's3_503.bin',
          mime: 'application/octet-stream',
          kind: AttachmentKind.file,
        ),
        throwsA(isA<ApiException>()),
      );

      final msgs = await alice.repo.messages(Conversation.directId('bob'));
      final attId = msgs.single.id;
      final after503 = (await alice.repo.message(attId))!;
      expect(after503.status, MessageStatus.failed);
      expect(after503.attachment!.transferState,
          AttachmentTransferState.failed);
      expect(after503.attachment!.errorCode, 'upload_failed');
      expect(m.outbox.retryScheduled, isFalse);

      // Storage recovers -> manual "Send again" uploads and sends cleanly.
      server.failPutWithStatus = null;
      await m.retryAttachmentUpload(attId);
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      expect(server.sentDirect, hasLength(1));
    });
  });

  group('F-34/F-35: background upload, manual retry, server errors, PUT idle timeout & edge cases',
      () {
    late Directory tmp;
    late Party alice, bob, carol;
    late DateTime now;
    late _FakeServer server;
    late AttachmentStorage storage;
    late Messenger m;

    Messenger buildMessenger({
      Duration putIdleTimeout = AttachmentService.defaultPutIdleTimeout,
      Duration? putResponseTimeout,
      Timer Function(Duration, void Function())? timerFactory,
      Stream<List<int>> Function(File file)? openReadForTest,
    }) {
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server,
        onTokens: (_) async {},
      )..restore(_tokens('alice', 'dev-a'));
      final guard = ApiGuard(null);
      final attSvc = AttachmentService(
        api: api,
        repo: alice.repo,
        guard: guard,
        storage: storage,
        clock: () => now,
        putIdleTimeout: putIdleTimeout,
        putResponseTimeout: putResponseTimeout,
        timerFactory: timerFactory,
        openReadForTest: openReadForTest,
      );
      return Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
        attachments: attSvc,
        clock: () => now,
      );
    }

    Future<void> waitUntil(Future<bool> Function() cond) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!await cond()) {
        if (DateTime.now().isAfter(deadline)) {
          fail('timed out waiting for condition');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('f34_review_');
      now = DateTime(2026, 12, 18, 12, 0, 0);
      alice = Party('alice', 'dev-a', '${tmp.path}/alice');
      bob = Party('bob', 'dev-b', '${tmp.path}/bob');
      carol = Party('carol', 'dev-c', '${tmp.path}/carol');
      await alice.init();
      await bob.init();
      await carol.init();
      await alice.addContact(bob);
      await bob.addContact(alice);
      await alice.addContact(carol);
      await carol.addContact(alice);
      storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/att',
        cacheDirectory: '${tmp.path}/cache',
      );
      server = _FakeServer(
        claimFor: (uid) =>
            uid == 'carol' ? carol.claimResponse() : bob.claimResponse(),
        clock: () => now,
      );
      m = buildMessenger();
    });

    tearDown(() async {
      m.dispose();
      await alice.close();
      await bob.close();
      await carol.close();
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('1: slow upload started by beforeFlush in chat A does not block deferred or new texts in chat B',
        () async {
      final src = await _writeFile(tmp, 'big_video.bin', '100mb-simulated');
      server.offline = true;
      final attA = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'big_video.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final deferredB = await m.sendText('carol', 'deferred for carol');

      final putStarted = Completer<void>();
      final putGate = Completer<void>();
      server.onBeforePut = (_, _) async {
        if (!putStarted.isCompleted) putStarted.complete();
        await putGate.future;
      };

      // Network returns -> flushOutbox starts chat A's upload in background
      // and sends chat B's deferred text IMMEDIATELY without waiting for PUT.
      server.offline = false;
      await m.flushOutbox();
      await putStarted.future;

      expect((await alice.repo.message(deferredB))!.status, MessageStatus.sent);
      expect((await alice.repo.message(attA))!.status, MessageStatus.pending);

      // A brand-new text in chat B also sends immediately while chat A PUT hangs.
      final newB = await m.sendText('carol', 'new for carol');
      await m.flushOutbox();
      expect((await alice.repo.message(newB))!.status, MessageStatus.sent);
      expect((await alice.repo.message(attA))!.status, MessageStatus.pending);

      // Unblock chat A PUT -> chat A finishes and sends on its own without
      // another manual flushOutbox().
      putGate.complete();
      await waitUntil(
          () async => (await alice.repo.message(attA))!.status == MessageStatus.sent);
    });

    test('2: manual Send again while offline queues failed attachment and sends automatically once online',
        () async {
      final src = await _writeFile(tmp, 'retry_off.bin', 'retry-payload');

      // Initial upload fails permanently with 400 from storage -> failed.
      server.failPutWithStatus = 400;
      await expectLater(
        m.sendAttachment(
          'bob',
          sourcePath: src.path,
          originalName: 'retry_off.bin',
          mime: 'application/octet-stream',
          kind: AttachmentKind.file,
        ),
        throwsA(isA<ApiException>()),
      );
      final msgs = await alice.repo.messages(Conversation.directId('bob'));
      final attId = msgs.single.id;
      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.attachment(attId))!.transferState,
          AttachmentTransferState.failed);

      // User taps "Send again" while offline -> transitions to pending (not
      // stuck in failed/uploading!), no exception thrown.
      server.failPutWithStatus = null;
      server.offline = true;
      await m.retryAttachmentUpload(attId);
      final queued = (await alice.repo.message(attId))!;
      expect(queued.status, MessageStatus.pending);
      expect(queued.attachment!.transferState, AttachmentTransferState.uploading);
      expect(queued.attachment!.errorCode, 'network');

      // Network returns -> uploads and sends automatically.
      server.offline = false;
      await m.flushOutbox();
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
    });

    test('3a: 4xx from storage PUT (e.g. 400/404) marks attachment failed and lets following text send',
        () async {
      final src = await _writeFile(tmp, 'bad_400.bin', 'reject-me');
      server.offline = true;
      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'bad_400.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendText('bob', 'after 400');

      server.offline = false;
      server.failPutWithStatus = 400;
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.attachment(attId))!.transferState,
          AttachmentTransferState.failed);
      expect((await alice.repo.attachment(attId))!.errorCode, 'storage_rejected');
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
    });

    test('F-35: 503 on reserve, PUT, and /complete marks failed immediately and unblocks following text (1:1)',
        () async {
      for (final stage in ['reserve', 'put', 'complete']) {
        server.failReserveWithStatus = null;
        server.failReserveWithCode = null;
        server.failPutWithStatus = null;
        server.failCompleteWithStatus = null;
        server.failCompleteWithCode = null;
        final sentBefore = server.sentDirect.length;

        final src = await _writeFile(tmp, 'fail_$stage.bin', 'payload-$stage');
        server.offline = true;
        final attId = await m.sendAttachment(
          'bob',
          sourcePath: src.path,
          originalName: 'fail_$stage.bin',
          mime: 'application/octet-stream',
          kind: AttachmentKind.file,
        );
        final textId = await m.sendText('bob', 'after $stage 503');

        server.offline = false;
        if (stage == 'reserve') {
          server.failReserveWithStatus = 503;
          server.failReserveWithCode = 'internal';
        } else if (stage == 'put') {
          server.failPutWithStatus = 503;
        } else {
          server.failCompleteWithStatus = 503;
          server.failCompleteWithCode = 'internal';
        }

        await m.flushOutbox();
        // Following text must be sent automatically via kick without another
        // flushOutbox() call.
        await waitUntil(
            () async => (await alice.repo.message(textId))!.status == MessageStatus.sent);

        final failedMsg = (await alice.repo.message(attId))!;
        expect(failedMsg.status, MessageStatus.failed, reason: stage);
        expect(failedMsg.attachment!.transferState,
            AttachmentTransferState.failed,
            reason: stage);
        expect(failedMsg.attachment!.errorCode,
            stage == 'put' ? 'upload_failed' : 'internal',
            reason: stage);
        expect(server.sentDirect.length, sentBefore + 1, reason: stage);
      }
    });

    test('F-35: 503 on reserve, PUT, and /complete marks failed immediately and unblocks following group text',
        () async {
      const gid = 'g-503';
      await _seedGroup(alice, bob, gid);

      for (final stage in ['reserve', 'put', 'complete']) {
        server.failReserveWithStatus = null;
        server.failReserveWithCode = null;
        server.failPutWithStatus = null;
        server.failCompleteWithStatus = null;
        server.failCompleteWithCode = null;
        final sentBefore = server.sentGroup.length;

        final src = await _writeFile(tmp, 'gfail_$stage.bin', 'gpayload-$stage');
        server.offline = true;
        final attId = await m.sendGroupAttachment(
          gid,
          sourcePath: src.path,
          originalName: 'gfail_$stage.bin',
          mime: 'application/octet-stream',
          kind: AttachmentKind.file,
        );
        final textId = await m.sendGroupText(gid, 'group after $stage 503');

        server.offline = false;
        if (stage == 'reserve') {
          server.failReserveWithStatus = 503;
          server.failReserveWithCode = 'internal';
        } else if (stage == 'put') {
          server.failPutWithStatus = 503;
        } else {
          server.failCompleteWithStatus = 503;
          server.failCompleteWithCode = 'internal';
        }

        await m.flushOutbox();
        await waitUntil(
            () async => (await alice.repo.message(textId))!.status == MessageStatus.sent);

        final failedMsg = (await alice.repo.message(attId))!;
        expect(failedMsg.status, MessageStatus.failed, reason: stage);
        expect(failedMsg.attachment!.transferState,
            AttachmentTransferState.failed,
            reason: stage);
        expect(failedMsg.attachment!.errorCode,
            stage == 'put' ? 'upload_failed' : 'internal',
            reason: stage);
        expect(server.sentGroup.length, sentBefore + 1, reason: stage);
      }
    });

    test('F-35: manual Send again after 503 fails again on 503, waits if offline, and sends once online',
        () async {
      final src = await _writeFile(tmp, 'manual_503.bin', 'manual-retry');
      server.failPutWithStatus = 503;

      await expectLater(
        m.sendAttachment(
          'bob',
          sourcePath: src.path,
          originalName: 'manual_503.bin',
          mime: 'application/octet-stream',
          kind: AttachmentKind.file,
        ),
        throwsA(isA<ApiException>()),
      );
      final msgs = await alice.repo.messages(Conversation.directId('bob'));
      final attId = msgs.single.id;
      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);

      // Manual retry while server still returns 503 -> failed again.
      await expectLater(
        m.retryAttachmentUpload(attId),
        throwsA(isA<ApiException>()),
      );
      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.attachment(attId))!.transferState,
          AttachmentTransferState.failed);
      expect((await alice.repo.attachment(attId))!.errorCode, 'upload_failed');

      // Manual retry while offline -> waits for network (pending + errorCode 'network').
      server.failPutWithStatus = null;
      server.offline = true;
      await m.retryAttachmentUpload(attId);
      final waiting = (await alice.repo.message(attId))!;
      expect(waiting.status, MessageStatus.pending);
      expect(waiting.attachment!.transferState, AttachmentTransferState.uploading);
      expect(waiting.attachment!.errorCode, 'network');

      // Network returns -> uploads and sends automatically.
      server.offline = false;
      await m.flushOutbox();
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
    });

    test('offline for 10+ hours with 15+ flush attempts waits indefinitely and keeps photo->text order',
        () async {
      final src = await _writeFile(tmp, 'metro.bin', 'metro-offline-photo');
      server.offline = true;

      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'metro.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
        caption: 'from metro',
      );
      final textId = await m.sendText('bob', 'text after metro photo');

      // Simulate 16 flushes over 10+ hours while completely offline.
      for (var i = 0; i < 16; i++) {
        now = now.add(const Duration(minutes: 40));
        await m.flushOutbox();
        await m.attachments!.waitForActiveUploads();
      }

      final mid = (await alice.repo.message(attId))!;
      expect(mid.status, MessageStatus.pending);
      expect(mid.attachment!.transferState, AttachmentTransferState.uploading);
      expect(mid.attachment!.errorCode, 'network');
      expect((await alice.repo.message(textId))!.status, MessageStatus.pending);

      // Connectivity returns -> photo sends FIRST, text SECOND.
      server.offline = false;
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      expect(server.sentDirect, hasLength(2));
      expect(server.sentDirect[0]['attachment_ids'], isNotEmpty);
      expect(server.sentDirect[1]['attachment_ids'], isNull);
    });

    test('4: confirmKeyChange with unuploaded large attachment does not block sendText in another chat',
        () async {
      // Simulate Bob's key changed while offline, Alice queues an attachment.
      final bob2 = Party('bob', 'dev-b2', '${tmp.path}/bob2');
      await bob2.init();
      addTearDown(bob2.close);
      await alice.repo.upsertContact({
        'user_id': 'bob',
        'display_name': 'Bob',
        'devices': [
          {
            'device_id': bob2.deviceId,
            'identity_key': base64Encode(bob2.keys.identityPublicKey),
          }
        ],
      });

      final src = await _writeFile(tmp, 'blocked_big.bin', 'big-blocked');
      server.offline = true;
      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'blocked_big.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      // Prepare while offline -> needsConfirmation marks it blocked (never uploaded).
      await m.flushOutbox();
      expect((await alice.repo.message(attId))!.status, MessageStatus.blocked);
      expect((await alice.repo.attachment(attId))!.attachmentId, isNull);

      // Online again; gate PUT so Bob's upload hangs while we test Carol's chat.
      final putStarted = Completer<void>();
      final putGate = Completer<void>();
      server.offline = false;
      server.claimFor = (uid) =>
          uid == 'carol' ? carol.claimResponse() : bob2.claimResponse();
      server.onBeforePut = (_, _) async {
        if (!putStarted.isCompleted) putStarted.complete();
        await putGate.future;
      };

      final seen = (await alice.repo.contact('bob'))!;
      await m.confirmKeyChange('bob', seen: seen);
      await m.trustWorkDone;
      await putStarted.future;

      // While Bob's upload is blocked, sendText to Carol succeeds immediately!
      final carolMsgId = await m.sendText('carol', 'not blocked by bob upload');
      await m.flushOutbox();
      expect((await alice.repo.message(carolMsgId))!.status, MessageStatus.sent);
      expect((await alice.repo.message(attId))!.status, MessageStatus.pending);

      // Unblock Bob's PUT -> Bob's attachment finishes and sends on its own.
      putGate.complete();
      await waitUntil(
          () async => (await alice.repo.message(attId))!.status == MessageStatus.sent);
    });

    test('killed mid-upload with status=uploading resumes and sends on next start',
        () async {
      final src = await _writeFile(tmp, 'killed.bin', 'killed-mid-upload');
      final msgId = await m.attachments!.prepareOutgoing(
        conversationId: Conversation.directId('bob'),
        sourcePath: src.path,
        originalName: 'killed.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      // App was killed while status was still `uploading` (never transitioned to `pending`).
      expect((await alice.repo.message(msgId))!.status, MessageStatus.uploading);

      m.dispose();
      m = buildMessenger();
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(msgId))!.status, MessageStatus.sent);
      expect(server.sentDirect, hasLength(1));
    });

    test('cancelling an in-flight upload sends text queued behind it and never sends the attachment',
        () async {
      final src = await _writeFile(tmp, 'cancel_mid.bin', 'cancel-in-flight');
      final putStarted = Completer<void>();
      final putGate = Completer<void>();
      server.onBeforePut = (_, _) async {
        if (!putStarted.isCompleted) putStarted.complete();
        await putGate.future;
      };

      final sendFuture = m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'cancel_mid.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await putStarted.future;

      final textId = await m.sendText('bob', 'after cancelled in-flight');
      expect((await alice.repo.message(textId))!.status, MessageStatus.pending);

      final attId = (await alice.repo.messages(Conversation.directId('bob')))
          .firstWhere((msg) => msg.attachment != null)
          .id;
      final sendExpect =
          expectLater(sendFuture, throwsA(isA<AttachmentCancelledException>()));
      expect(await m.cancelAttachmentUpload(attId), isTrue);
      putGate.complete();
      await sendExpect;

      await waitUntil(
          () async => (await alice.repo.message(textId))!.status == MessageStatus.sent);
      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.attachment(attId))!.transferState,
          AttachmentTransferState.cancelled);
      expect(server.sentDirect, hasLength(1));
      final payloads = await _decryptDirectAll(bob, alice, server.sentDirect);
      expect(payloads.single['type'], 'text');
      expect(payloads.single['body'], 'after cancelled in-flight');
    });

    test('expired (>30d) committed attachment re-uploads via preparePending with fresh attachment_id',
        () async {
      final src = await _writeFile(tmp, 'old30d.bin', 'reupload-after-30d');
      final attId = await m.attachments!.prepareOutgoing(
        conversationId: Conversation.directId('bob'),
        sourcePath: src.path,
        originalName: 'old30d.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final committed = await m.attachments!.uploadAndCommit(attId);
      final oldServerId = committed.attachmentId!;
      await alice.repo.updateAttachmentMessageStatusIfNotCancelled(
          attId, MessageStatus.pending);

      // Advance clock 31 days -> attachment_expires_at is past the 30-day window.
      now = now.add(const Duration(days: 31));
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      final updated = (await alice.repo.attachment(attId))!;
      expect(updated.attachmentId, isNotNull);
      expect(updated.attachmentId, isNot(oldServerId));
      expect(server.sentDirect.single['attachment_ids'], [updated.attachmentId]);
    });

    test('confirmKeyChange sends blocked text queued behind a blocked unuploaded attachment',
        () async {
      final bob2 = Party('bob', 'dev-b2', '${tmp.path}/bob2_seq');
      await bob2.init();
      addTearDown(bob2.close);
      await alice.repo.upsertContact({
        'user_id': 'bob',
        'display_name': 'Bob',
        'devices': [
          {
            'device_id': bob2.deviceId,
            'identity_key': base64Encode(bob2.keys.identityPublicKey),
          }
        ],
      });

      final src = await _writeFile(tmp, 'blk_att.bin', 'blocked-att');
      server.offline = true;
      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'blk_att.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendText('bob', 'blocked text behind att');
      await m.flushOutbox();
      expect((await alice.repo.message(attId))!.status, MessageStatus.blocked);
      expect((await alice.repo.message(textId))!.status, MessageStatus.blocked);

      server.offline = false;
      server.claimFor = (_) => bob2.claimResponse();
      final seen = (await alice.repo.contact('bob'))!;
      await m.confirmKeyChange('bob', seen: seen);
      await m.trustWorkDone;
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      expect(server.sentDirect, hasLength(2));
      expect(server.sentDirect[0]['attachment_ids'], isNotEmpty);
      expect(server.sentDirect[1]['attachment_ids'], isNull);
    });

    test('F-35: upload_incomplete twice in one attempt marks failed immediately and unblocks following text',
        () async {
      final src = await _writeFile(tmp, 'incomp.bin', 'incomplete-forever');
      server.offline = true;
      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'incomp.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendText('bob', 'after incomplete');

      server.offline = false;
      server.failCompleteWithCode = 'upload_incomplete';
      await m.flushOutbox();
      await waitUntil(
          () async => (await alice.repo.message(textId))!.status == MessageStatus.sent);

      // One automatic re-PUT inside the attempt (2 PUTs, 2 /complete calls),
      // then immediately failed.
      expect(server.putCalls, 2);
      expect(server.completeCalls, 2);
      expect((await alice.repo.message(attId))!.status, MessageStatus.failed);
      expect((await alice.repo.attachment(attId))!.transferState,
          AttachmentTransferState.failed);
      expect((await alice.repo.attachment(attId))!.errorCode,
          'upload_incomplete');
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
    });

    test('2.1: unexpected non-API error in background upload schedules outbox retry',
        () async {
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server,
        onTokens: (_) async {},
      )..restore(_tokens('alice', 'dev-a'));
      final throwingAtt = _ThrowingAttachmentService(
        onEnsure: (_) => Future.error(const FormatException('unexpected local glitch')),
      );
      final m2 = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: alice.userId,
        deviceId: alice.deviceId,
        attachments: throwingAtt,
        clock: () => now,
      );
      addTearDown(m2.dispose);

      // Seed an unuploaded pending attachment.
      await alice.repo.write((w) async {
        await alice.repo.saveOutgoing(
          w,
          ChatMessage(
            id: 'att-glitch',
            conversationId: Conversation.directId('bob'),
            outgoing: true,
            body: '',
            sentAt: now,
            status: MessageStatus.pending,
          ),
        );
        await alice.repo.saveAttachment(
          w,
          AttachmentRecord(
            messageId: 'att-glitch',
            conversationId: Conversation.directId('bob'),
            outgoing: true,
            key: Uint8List(32),
            digest: Uint8List(32),
            size: 10,
            paddedSize: 512,
            ciphertextSize: 556,
            name: 'g.bin',
            mime: 'application/octet-stream',
            kind: AttachmentKind.file,
            localPath: 'g.enc',
            transferState: AttachmentTransferState.uploading,
            createdAt: now,
          ),
        );
      });

      await m2.flushOutbox();
      await waitUntil(() async => m2.outbox.retryScheduled);
      expect((await alice.repo.message('att-glitch'))!.status,
          MessageStatus.pending);
    });

    test('2.2: starting a resumed upload clears stale error_code so UI shows Uploading instead of Waiting for network',
        () async {
      final src = await _writeFile(tmp, 'clear_err.bin', 'clear-error-code');
      server.offline = true;
      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'clear_err.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      expect((await alice.repo.attachment(attId))!.errorCode, 'network');

      // Pause inside PUT on the resumed attempt and inspect errorCode.
      final putStarted = Completer<void>();
      final putGate = Completer<void>();
      server.offline = false;
      server.onBeforePut = (_, _) async {
        if (!putStarted.isCompleted) putStarted.complete();
        await putGate.future;
      };

      await m.flushOutbox();
      await putStarted.future;

      final duringPut = (await alice.repo.attachment(attId))!;
      expect(duringPut.transferState, AttachmentTransferState.uploading);
      expect(duringPut.errorCode, isNull);

      putGate.complete();
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
    });

    test('2.3: concurrent ensureUploadedForSend on expired (>30d) attachment performs only one reserve/PUT',
        () async {
      final src = await _writeFile(tmp, 'race30d.bin', 'concurrent-30d');
      final attId = await m.attachments!.prepareOutgoing(
        conversationId: Conversation.directId('bob'),
        sourcePath: src.path,
        originalName: 'race30d.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final oldCommitted = await m.attachments!.uploadAndCommit(attId);
      final oldServerId = oldCommitted.attachmentId!;
      expect(server.reserveCalls, 1);

      // Expire the attachment (>30 days) and fire two concurrent calls.
      now = now.add(const Duration(days: 31));
      final results = await Future.wait([
        m.attachments!.ensureUploadedForSend(attId),
        m.attachments!.ensureUploadedForSend(attId),
      ]);

      expect(server.reserveCalls, 2); // 1 initial + 1 re-upload (not 3!)
      expect(server.putCalls, 2);
      expect(results[0].attachmentId, results[1].attachmentId);
      expect(results[0].attachmentId, isNot(oldServerId));
    });

    test('2.4: dispose during in-flight reserve writes nothing to DB',
        () async {
      final src = await _writeFile(tmp, 'dispose_res.bin', 'dispose-test');
      final msgId = await m.attachments!.prepareOutgoing(
        conversationId: Conversation.directId('bob'),
        sourcePath: src.path,
        originalName: 'dispose_res.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final resStarted = Completer<void>();
      final resGate = Completer<void>();
      server.onBeforeReserve = (_) async {
        if (!resStarted.isCompleted) resStarted.complete();
        await resGate.future;
      };

      final uploadFuture = m.attachments!.uploadAndCommit(msgId);
      await resStarted.future;

      // Dispose Messenger while reserve HTTP call is in flight.
      m.dispose();
      resGate.complete();
      await expectLater(
        uploadFuture,
        throwsA(isA<AttachmentDisposedException>()),
      );

      // DB row was NOT updated with upload_id after dispose.
      final after = (await alice.repo.attachment(msgId))!;
      expect(after.uploadId, isNull);
    });

    test('F-35: 403 refreshes URL and succeeds; 410 re-reserves and succeeds without failed',
        () async {
      // 1) 403 on PUT -> refreshes URL via /url and succeeds without failed.
      final src403 = await _writeFile(tmp, 'ref403.bin', 'refresh-on-403');
      var returned403 = false;
      server.onBeforePut = (_, _) async {
        if (!returned403) {
          returned403 = true;
          server.failPutWithStatus = 403;
        } else {
          server.failPutWithStatus = null;
        }
      };
      final id403 = await m.sendAttachment(
        'bob',
        sourcePath: src403.path,
        originalName: 'ref403.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await m.flushOutbox();
      await m.waitForBackgroundUploads();
      expect(returned403, isTrue);
      expect((await alice.repo.message(id403))!.status, MessageStatus.sent);
      expect(server.reserveCalls, 1);

      // 2) 410 on PUT -> clears reservation, reserves a new slot, and succeeds.
      final src410 = await _writeFile(tmp, 'exp410.bin', 're-reserve-on-410');
      var returned410 = false;
      server.onBeforePut = (_, _) async {
        if (!returned410) {
          returned410 = true;
          server.failPutWithStatus = 410;
        } else {
          server.failPutWithStatus = null;
        }
      };
      final id410 = await m.sendAttachment(
        'bob',
        sourcePath: src410.path,
        originalName: 'exp410.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await m.flushOutbox();
      await m.waitForBackgroundUploads();
      expect(returned410, isTrue);
      expect((await alice.repo.message(id410))!.status, MessageStatus.sent);
      expect(server.reserveCalls, 3); // 1 from 403 + 2 (initial + re-reserve)
    });

    test('F-35: PUT idle timeout aborts hung upload as network pause, then resumes and sends when online',
        () async {
      final scheduled = <_FakeOneShotTimer>[];
      m.dispose();
      m = buildMessenger(
        putIdleTimeout: AttachmentService.defaultPutIdleTimeout,
        timerFactory: (duration, callback) {
          final t = _FakeOneShotTimer(duration, callback);
          scheduled.add(t);
          return t;
        },
      );

      final src = await _writeFile(tmp, 'hung_put.bin', 'hung-put-payload');
      final putHung = Completer<void>();
      server.hangPutBeforeRead = true;
      server.hangPutRelease = Completer<void>();
      server.onPutHung = () {
        if (!putHung.isCompleted) putHung.complete();
      };

      final sendFuture = m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'hung_put.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await putHung.future;

      // Active idle timer must be scheduled for defaultPutIdleTimeout (30s).
      final active = scheduled.where((t) => t.isActive).toList();
      expect(active, isNotEmpty);
      expect(active.last.duration, AttachmentService.defaultPutIdleTimeout);

      // Fire the fake 30s idle timer -> PUT aborts as NetworkException.
      active.last.fire();
      final attId = await sendFuture;

      expect(m.attachments!.isUploading(attId), isFalse);
      final paused = (await alice.repo.message(attId))!;
      expect(paused.status, MessageStatus.pending);
      expect(paused.attachment!.transferState, AttachmentTransferState.uploading);
      expect(paused.attachment!.errorCode, 'network');
      expect(m.outbox.retryScheduled, isTrue);

      // Queue a text behind the paused attachment to verify order is preserved.
      final textId = await m.sendText('bob', 'after hung put');

      // Network recovers -> flushOutbox resumes upload (reusing the reserved
      // upload_id) and sends attachment first, text second.
      server.hangPutBeforeRead = false;
      server.hangPutRelease!.complete();
      await m.flushOutbox();
      await m.waitForBackgroundUploads();

      expect(server.reserveCalls, 1);
      expect(server.putCalls, 2);
      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
      expect(server.sentDirect, hasLength(2));
      expect(server.sentDirect[0]['attachment_ids'], isNotEmpty);
      expect(server.sentDirect[1]['attachment_ids'], isNull);

      // Also verify idle timeout when body finishes streaming but server hangs
      // before sending HTTP response headers (the `responseFuture` race).
      final src2 = await _writeFile(tmp, 'hung_resp.bin', 'hung-resp-payload');
      final respHung = Completer<void>();
      final respRelease = Completer<void>();
      server.onBeforePut = (_, _) async {
        if (!respHung.isCompleted) respHung.complete();
        await respRelease.future;
      };

      final sendFuture2 = m.sendAttachment(
        'bob',
        sourcePath: src2.path,
        originalName: 'hung_resp.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await respHung.future;

      final activeResp = scheduled.where((t) => t.isActive).toList();
      expect(activeResp, isNotEmpty);
      expect(activeResp.last.duration, AttachmentService.defaultPutIdleTimeout);
      activeResp.last.fire();

      final attId2 = await sendFuture2;
      expect(m.attachments!.isUploading(attId2), isFalse);
      final paused2 = (await alice.repo.message(attId2))!;
      expect(paused2.status, MessageStatus.pending);
      expect(paused2.attachment!.errorCode, 'network');

      server.onBeforePut = null;
      respRelease.complete();
      await m.flushOutbox();
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(attId2))!.status, MessageStatus.sent);
      expect(scheduled.where((t) => t.isActive), isEmpty);
    });

    test('F-35 review #1: slow chunked upload >30s total succeeds, 40-60s response wait on 1 MiB succeeds, exceeding response limit times out, no timers leak',
        () async {
      // 1) Slow streaming: 3 chunks spaced 20s apart (60s > 30s idle timeout)
      //    must NOT time out because each chunk resets the 30s idle timer.
      final timers = _FakeClockTimers();
      late StreamController<List<int>> slowFile;
      final fileSubscribed = Completer<void>();
      var useSlowStream = true;
      m.dispose();
      m = buildMessenger(
        timerFactory: timers.schedule,
        openReadForTest: (f) {
          if (!useSlowStream) return f.openRead();
          slowFile = StreamController<List<int>>(
            onListen: () {
              if (!fileSubscribed.isCompleted) fileSubscribed.complete();
            },
          );
          return slowFile.stream;
        },
      );

      final srcSlow = await _writeFile(tmp, 'slow.bin', 'slow-upload-data');
      final sendSlow = m.sendAttachment(
        'bob',
        sourcePath: srcSlow.path,
        originalName: 'slow.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await fileSubscribed.future;
      final encPath = storage.resolveCiphertextPath(
          (await alice.repo.messages(Conversation.directId('bob')))
              .single
              .attachment!
              .localPath!);
      final allBytes = await File(encPath).readAsBytes();
      final part = allBytes.length ~/ 3;

      timers.advance(const Duration(seconds: 20));
      slowFile.add(allBytes.sublist(0, part));
      await Future<void>.delayed(Duration.zero);
      timers.advance(const Duration(seconds: 20));
      slowFile.add(allBytes.sublist(part, part * 2));
      await Future<void>.delayed(Duration.zero);
      timers.advance(const Duration(seconds: 20));
      slowFile.add(allBytes.sublist(part * 2));
      await slowFile.close();

      final slowId = await sendSlow;
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(slowId))!.status, MessageStatus.sent);
      expect(timers.active, isEmpty);

      // 2) 1 MiB attachment: response arrives after 50s (within ~102s response
      //    limit) -> must NOT time out, and leaves no active timers.
      useSlowStream = false;
      final bigFile = File('${tmp.path}/big_1mib.bin');
      await bigFile.writeAsBytes(Uint8List(1024 * 1024));
      final respReady1 = Completer<void>();
      final respGate1 = Completer<void>();
      server.onBeforePut = (_, _) async {
        if (!respReady1.isCompleted) respReady1.complete();
        await respGate1.future;
      };

      final sendBig1 = m.sendAttachment(
        'bob',
        sourcePath: bigFile.path,
        originalName: 'big_1mib.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await respReady1.future;
      // Wait for `_putCiphertext` to finish `bodyDone` and arm the larger
      // response-header timer (> 30s for a 1 MiB file).
      await waitUntil(() async => timers.active
          .any((t) => t.duration > AttachmentService.defaultPutIdleTimeout));
      // Advance 50s while waiting for response headers -> must still be alive.
      timers.advance(const Duration(seconds: 50));
      await Future<void>.delayed(Duration.zero);
      expect(timers.active, isNotEmpty);
      respGate1.complete();

      final bigId1 = await sendBig1;
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(bigId1))!.status, MessageStatus.sent);
      expect(timers.active, isEmpty);

      // 3) 1 MiB attachment: response never arrives past the ~102s limit ->
      //    times out as network pause and succeeds when server responds later.
      final respReady2 = Completer<void>();
      final respGate2 = Completer<void>();
      server.onBeforePut = (_, _) async {
        if (!respReady2.isCompleted) respReady2.complete();
        await respGate2.future;
      };

      final sendBig2 = m.sendAttachment(
        'bob',
        sourcePath: bigFile.path,
        originalName: 'big_1mib_2.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await respReady2.future;
      await waitUntil(() async => timers.active
          .any((t) => t.duration > AttachmentService.defaultPutIdleTimeout));
      timers.advance(const Duration(seconds: 50));
      await Future<void>.delayed(Duration.zero);
      expect(timers.active, isNotEmpty);
      // Advance past the computed response timeout (~102s total).
      timers.advance(const Duration(seconds: 60));

      final bigId2 = await sendBig2;
      final pausedBig = (await alice.repo.message(bigId2))!;
      expect(pausedBig.status, MessageStatus.pending);
      expect(pausedBig.attachment!.errorCode, 'network');
      expect(timers.active, isEmpty);

      server.onBeforePut = null;
      respGate2.complete();
      await m.flushOutbox();
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(bigId2))!.status, MessageStatus.sent);
      expect(timers.active, isEmpty);
    });

    test('F-35 review #2: timeout, cancelUpload, and dispose abort AbortableStreamedRequest and close file stream',
        () async {
      for (final mode in ['timeout', 'cancel', 'dispose']) {
        final timers = _FakeClockTimers();
        var aborted = false;
        var fileClosed = false;
        final streamListening = Completer<void>();
        late StreamController<List<int>> fileCtrl;

        server.onPutRequest = (req, _) {
          expect(req, isA<http.Abortable>(), reason: mode);
          final trigger = (req as http.Abortable).abortTrigger;
          expect(trigger, isNotNull, reason: mode);
          unawaited(trigger!.then((_) => aborted = true));
        };

        m.dispose();
        m = buildMessenger(
          timerFactory: timers.schedule,
          openReadForTest: (_) {
            fileCtrl = StreamController<List<int>>(
              onListen: () {
                if (!streamListening.isCompleted) streamListening.complete();
              },
              onCancel: () {
                fileClosed = true;
              },
            );
            return fileCtrl.stream;
          },
        );

        final src = await _writeFile(tmp, 'abort_$mode.bin', 'abort-$mode');
        final msgId = await m.attachments!.prepareOutgoing(
          conversationId: Conversation.directId('bob'),
          sourcePath: src.path,
          originalName: 'abort_$mode.bin',
          mime: 'application/octet-stream',
          kind: AttachmentKind.file,
        );
        final uploadFuture = m.attachments!.uploadAndCommit(msgId);
        await streamListening.future;

        if (mode == 'timeout') {
          final uploadExpect =
              expectLater(uploadFuture, throwsA(isA<NetworkException>()));
          timers.advance(AttachmentService.defaultPutIdleTimeout);
          await uploadExpect;
        } else if (mode == 'cancel') {
          final uploadExpect = expectLater(
              uploadFuture, throwsA(isA<AttachmentCancelledException>()));
          await m.cancelAttachmentUpload(msgId);
          await uploadExpect;
        } else {
          final uploadExpect = expectLater(
              uploadFuture, throwsA(isA<AttachmentDisposedException>()));
          m.dispose();
          await uploadExpect;
        }

        await Future<void>.delayed(Duration.zero);
        expect(aborted, isTrue, reason: '$mode must complete abortTrigger');
        expect(fileClosed, isTrue, reason: '$mode must close file stream');
        expect(timers.active, isEmpty, reason: '$mode must cancel timers');
        if (!fileCtrl.isClosed) {
          unawaited(fileCtrl.close());
        }
      }
      server.onPutRequest = null;
    });

    test('F-35 review #3.3: local FileSystemException during PUT marks failed (local_file_missing) and unblocks text',
        () async {
      m.dispose();
      m = buildMessenger(
        openReadForTest: (_) =>
            Stream<List<int>>.error(const FileSystemException('Permission denied')),
      );

      final src = await _writeFile(tmp, 'unreadable.bin', 'cannot-read');
      server.offline = true;
      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'unreadable.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendText('bob', 'after unreadable file');

      server.offline = false;
      await m.flushOutbox();
      await waitUntil(() async =>
          (await alice.repo.message(textId))!.status == MessageStatus.sent);

      final failed = (await alice.repo.message(attId))!;
      expect(failed.status, MessageStatus.failed);
      expect(failed.attachment!.transferState, AttachmentTransferState.failed);
      expect(failed.attachment!.errorCode, 'local_file_missing');
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
    });

    test('F-35 review #3.4: retrying PUT resets stale bytes_transferred to 0 before sending',
        () async {
      final src = await _writeFile(tmp, 'reset_prog.bin', 'progress-reset');
      server.offline = true;
      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'reset_prog.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      // Simulate stale progress left from a previously interrupted PUT.
      await alice.repo.updateAttachment(
        attId,
        {'bytes_transferred': 500},
        conversationId: Conversation.directId('bob'),
      );
      expect((await alice.repo.attachment(attId))!.bytesTransferred, 500);

      final putStarted = Completer<void>();
      final putGate = Completer<void>();
      int? bytesAtPutStart;
      server.offline = false;
      server.hangPutBeforeRead = true;
      server.hangPutRelease = putGate;
      server.onPutHung = () {
        if (!putStarted.isCompleted) putStarted.complete();
      };

      await m.flushOutbox();
      await putStarted.future;
      bytesAtPutStart = (await alice.repo.attachment(attId))!.bytesTransferred;
      expect(bytesAtPutStart, 0);

      server.hangPutBeforeRead = false;
      putGate.complete();
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
    });

    test('F-35 review #3.5: 429 rate_limited on reserve marks failed immediately and unblocks text',
        () async {
      final src = await _writeFile(tmp, 'rl_429.bin', 'rate-limited');
      server.offline = true;
      final attId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'rl_429.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final textId = await m.sendText('bob', 'after 429 reserve');

      server.offline = false;
      server.failReserveWithStatus = 429;
      server.failReserveWithCode = 'rate_limited';
      await m.flushOutbox();
      await waitUntil(() async =>
          (await alice.repo.message(textId))!.status == MessageStatus.sent);

      final failed = (await alice.repo.message(attId))!;
      expect(failed.status, MessageStatus.failed);
      expect(failed.attachment!.transferState, AttachmentTransferState.failed);
      expect(failed.attachment!.errorCode, 'rate_limited');
      expect((await alice.repo.message(textId))!.status, MessageStatus.sent);
    });

    test('F-35 review #3.5: timeout while draining PUT response body aborts as network pause and resumes',
        () async {
      final timers = _FakeClockTimers();
      var aborted = false;
      late StreamController<List<int>> stalledBody;
      final bodyReading = Completer<void>();
      server.onPutRequest = (req, putIndex) {
        if (putIndex == 1) {
          final trigger = (req as http.Abortable).abortTrigger;
          unawaited(trigger!.then((_) => aborted = true));
        }
      };
      server.putResponseBodyFor = (putIndex) {
        if (putIndex == 1) {
          stalledBody = StreamController<List<int>>(
            onListen: () {
              if (!bodyReading.isCompleted) bodyReading.complete();
            },
          );
          return stalledBody.stream;
        }
        return const Stream<List<int>>.empty();
      };

      m.dispose();
      m = buildMessenger(timerFactory: timers.schedule);

      final src = await _writeFile(tmp, 'drain_stall.bin', 'drain-timeout');
      final sendFuture = m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'drain_stall.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await bodyReading.future;
      timers.advance(AttachmentService.defaultPutIdleTimeout);

      final attId = await sendFuture;
      await Future<void>.delayed(Duration.zero);
      expect(aborted, isTrue);
      expect(timers.active, isEmpty);
      final paused = (await alice.repo.message(attId))!;
      expect(paused.status, MessageStatus.pending);
      expect(paused.attachment!.errorCode, 'network');
      unawaited(stalledBody.close());

      // Next flush succeeds cleanly.
      server.putResponseBodyFor = null;
      server.onPutRequest = null;
      await m.flushOutbox();
      await m.waitForBackgroundUploads();
      expect((await alice.repo.message(attId))!.status, MessageStatus.sent);
      expect(timers.active, isEmpty);
    });
  });
}

class _FakeClockTimers {
  Duration _elapsed = Duration.zero;
  final List<_FakeOneShotTimer> all = [];

  Timer schedule(Duration duration, void Function() callback) {
    final t = _FakeOneShotTimer(duration, callback, fireAt: _elapsed + duration);
    all.add(t);
    return t;
  }

  List<_FakeOneShotTimer> get active => all.where((t) => t.isActive).toList();

  void advance(Duration delta) {
    _elapsed += delta;
    while (true) {
      final due = all
          .where((t) => t.isActive && t.fireAt <= _elapsed)
          .toList()
        ..sort((a, b) => a.fireAt.compareTo(b.fireAt));
      if (due.isEmpty) break;
      due.first.fire();
    }
  }
}

class _FakeOneShotTimer implements Timer {
  _FakeOneShotTimer(
    this.duration,
    this._callback, {
    this.fireAt = Duration.zero,
  });

  final Duration duration;
  final Duration fireAt;
  final void Function() _callback;
  bool _active = true;
  int _tick = 0;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    if (!_active) return;
    _active = false;
    _tick++;
    _callback();
  }
}

class _ThrowingAttachmentService implements AttachmentService {
  _ThrowingAttachmentService({required this.onEnsure});
  final Future<AttachmentRecord> Function(String messageId) onEnsure;

  @override
  bool isUploading(String messageId) => false;

  @override
  bool needsUpload(AttachmentRecord att) => true;

  @override
  Future<AttachmentRecord> ensureUploadedForSend(String messageId) =>
      onEnsure(messageId);

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
