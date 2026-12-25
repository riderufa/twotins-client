import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/attachments/filename_sanitizer.dart';
import 'package:messenger/chat/attachments/image_safety.dart';
import 'package:messenger/chat/attachments/open_policy.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/codec/payload_codec.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/chat/transport/api_guard.dart';
import 'package:messenger/storage/app_db.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'support/signal_party.dart';
import 'support/test_db.dart';

/// Unit tests for Ф-09 + Ф-10:
/// - Filename sanitization
/// - Descriptor validation (`file` / `group_file`)
/// - Upload reliability (lost complete, expired URL, upload_expired, 413/507,
///   restart resume, cancel)
/// - Outbox & `attachment_ids` ordering and retry immutability
/// - Held > 30 days re-upload with fresh `attachment_id`
/// - Group `stale_group_version` does not re-upload attachment
/// - Download reliability (expired URL, attachment_expired, Range resume,
///   disk full, corrupted ciphertext deleted)
/// - Deferred envelope (Ф-18) carrying an attachment after key confirmation
/// - Message deletion & orphan file cleanup
void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('attachments_test_');
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  // ------------------------------------------------------- Filename sanitizer
  group('FilenameSanitizer', () {
    test('neutralizes traversal, absolute paths, NUL, RLO, huge and empty names',
        () {
      expect(FilenameSanitizer.sanitize('../../x'), 'x');
      expect(FilenameSanitizer.sanitize('/etc/passwd'), 'passwd');
      expect(FilenameSanitizer.sanitize(r'C:\Users\bob\secret.pdf'), 'secret.pdf');
      expect(FilenameSanitizer.sanitize('foo\x00bar.txt'), 'foobar.txt');
      // RLO (U+202E) extension spoofing attack: "photo\u202Egpj.exe"
      final rlo = FilenameSanitizer.sanitize('photo\u202Egpj.exe');
      expect(rlo.contains('\u202E'), isFalse);
      expect(rlo, 'photogpj.exe');

      // 1000-character filename is bounded by UTF-8 bytes and keeps short extension.
      final longName = '${'a' * 1000}.pdf';
      final sanitizedLong = FilenameSanitizer.sanitize(longName);
      expect(utf8.encode(sanitizedLong).length,
          lessThanOrEqualTo(FilenameSanitizer.maxUtf8Bytes));
      expect(sanitizedLong.endsWith('.pdf'), isTrue);

      // 120 CJK ideographs (364 UTF-8 bytes > 255-byte FS limit) fit safely in 200 UTF-8 bytes.
      final cjkName = '${'漢' * 120}.pdf';
      final sanitizedCjk = FilenameSanitizer.sanitize(cjkName);
      expect(utf8.encode(sanitizedCjk).length,
          lessThanOrEqualTo(FilenameSanitizer.maxUtf8Bytes));
      expect(sanitizedCjk.endsWith('.pdf'), isTrue);

      // Empty / dots-only names get safe defaults.
      expect(FilenameSanitizer.sanitize(''), 'attachment');
      expect(FilenameSanitizer.sanitize('...'), 'attachment');
      expect(FilenameSanitizer.sanitize('/', kind: 'image'), 'image.jpg');
      expect(FilenameSanitizer.sanitize('\x00\x01', kind: 'video'), 'video.mp4');

      // Windows reserved names (including multi-dot) and forbidden chars.
      expect(FilenameSanitizer.sanitize('CON.txt'), '_CON.txt');
      expect(FilenameSanitizer.sanitize('CON.tar.gz'), '_CON.tar.gz');
      expect(FilenameSanitizer.sanitize('a:b*c?d.txt'), 'a_b_c_d.txt');
    });
  });

  // ------------------------------------------------------- PayloadCodec
  group('PayloadCodec attachment descriptors', () {
    const validUuid = '11111111-1111-4111-8111-111111111111';
    final key32 = base64Encode(List.filled(32, 7));
    final digest32 = base64Encode(List.filled(32, 9));

    Map<String, dynamic> validMap({String type = 'file'}) => {
          'v': 1,
          'type': type,
          'id': '22222222-2222-4222-8222-222222222222',
          'ts': 1700000000000,
          'caption': 'hello',
          'att': {
            'id': validUuid,
            'key': key32,
            'digest': digest32,
            'size': 1234,
            'name': 'doc.pdf',
            'mime': 'application/pdf',
            'kind': 'file',
            'width': 100,
            'height': 200,
            'duration_ms': 5000,
          },
        };

    Payload decodeMap(Map<String, dynamic> m) =>
        PayloadCodec.decode(Uint8List.fromList(utf8.encode(jsonEncode(m))));

    test('decodes valid file and group_file descriptors', () {
      final p1 = decodeMap(validMap(type: 'file'));
      expect(p1, isA<FilePayload>());
      final fp = p1 as FilePayload;
      expect(fp.attachment.id, validUuid);
      expect(fp.attachment.key.length, 32);
      expect(fp.attachment.digest.length, 32);
      expect(fp.attachment.size, 1234);
      expect(fp.caption, 'hello');

      final p2 = decodeMap(validMap(type: 'group_file'));
      expect(p2, isA<GroupFilePayload>());
    });

    test('rejects every invalid field as UnsupportedPayload without throwing',
        () {
      final cases = <String, void Function(Map<String, dynamic>)>{
        'wrong v': (m) => m['v'] = 2,
        'empty id': (m) => m['id'] = '',
        'caption not string': (m) => m['caption'] = 42,
        'caption too long': (m) => m['caption'] = 'x' * 20000,
        'missing att': (m) => m.remove('att'),
        'bad att.id uuid': (m) => (m['att'] as Map)['id'] = 'not-a-uuid',
        'bad key b64': (m) => (m['att'] as Map)['key'] = '!!!',
        'short key': (m) => (m['att'] as Map)['key'] = base64Encode([1, 2, 3]),
        'short digest': (m) =>
            (m['att'] as Map)['digest'] = base64Encode(List.filled(31, 1)),
        'negative size': (m) => (m['att'] as Map)['size'] = -1,
        'size > 100MiB': (m) =>
            (m['att'] as Map)['size'] = 100 * 1024 * 1024 + 1,
        'empty name': (m) => (m['att'] as Map)['name'] = '',
        'name too long': (m) => (m['att'] as Map)['name'] = 'a' * 1025,
        'empty mime': (m) => (m['att'] as Map)['mime'] = '',
        'mime too long': (m) => (m['att'] as Map)['mime'] = 'a' * 256,
        'unknown kind': (m) => (m['att'] as Map)['kind'] = 'audio',
        'zero width': (m) => (m['att'] as Map)['width'] = 0,
        'huge height': (m) => (m['att'] as Map)['height'] = 70000,
        'negative duration': (m) => (m['att'] as Map)['duration_ms'] = -1,
      };
      for (final entry in cases.entries) {
        final m = validMap();
        entry.value(m);
        final decoded = decodeMap(m);
        expect(decoded, isA<UnsupportedPayload>(),
            reason: 'expected UnsupportedPayload for ${entry.key}');
      }
    });
  });

  // ------------------------------------------------------- Upload & Download
  group('AttachmentService upload & download', () {
    Future<({
      Party party,
      AttachmentStorage storage,
      _FakeAttachmentServer server,
      ApiClient api,
      AttachmentService service,
    })> setupService({
      DateTime Function()? clock,
      void Function(int)? onWriteChunkForTest,
    }) async {
      final party = Party('alice', 'dev-a', '${tmp.path}/alice');
      await party.init();
      addTearDown(party.close);
      final storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/att',
        cacheDirectory: '${tmp.path}/cache',
      );
      final server = _FakeAttachmentServer(clock: clock);
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
        clock: clock,
      )..restore(_validTokens('alice', 'dev-a', clock: clock));
      final svc = AttachmentService(
        api: api,
        repo: party.repo,
        guard: ApiGuard(null),
        storage: storage,
        blobClient: server.client,
        clock: clock,
        onWriteChunkForTest: onWriteChunkForTest,
      );
      addTearDown(svc.dispose);
      return (
        party: party,
        storage: storage,
        server: server,
        api: api,
        service: svc,
      );
    }

    Future<File> makeSourceFile(String name, int size) async {
      final f = File('${tmp.path}/$name');
      await f.writeAsBytes(List.generate(size, (i) => (i * 13 + 5) & 0xFF));
      return f;
    }

    test('lost complete response repeats complete with same upload_id and gets same attachment_id',
        () async {
      final env = await setupService();
      final src = await makeSourceFile('lost.bin', 2048);
      final msgId = await env.service.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'lost.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );

      // Simulate server committing on complete, then network dropping response.
      env.server.dropCompleteResponseOnce = true;
      await expectLater(
        env.service.uploadAndCommit(msgId),
        throwsA(isA<NetworkException>()),
      );
      final mid = (await env.party.repo.attachment(msgId))!;
      expect(mid.transferState, AttachmentTransferState.uploaded);
      expect(mid.errorCode, 'complete_pending');
      final firstUploadId = mid.uploadId!;

      // Retry calls complete with the SAME upload_id and gets the SAME attachment_id.
      final committed = await env.service.uploadAndCommit(msgId);
      expect(committed.uploadId, firstUploadId);
      expect(committed.attachmentId, env.server.lastCommittedAttachmentId);
      expect(env.server.createUploadCalls, 1);
      expect(env.server.putCalls, 1);
      expect(env.server.completeCalls, 2);
    });

    test('expired upload URL (403) refreshes via /url without re-reserving',
        () async {
      final env = await setupService();
      final src = await makeSourceFile('expurl.bin', 1024);
      final msgId = await env.service.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'expurl.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      env.server.failFirstPutWith403 = true;
      final committed = await env.service.uploadAndCommit(msgId);
      expect(committed.attachmentId, isNotNull);
      expect(env.server.createUploadCalls, 1);
      expect(env.server.refreshUrlCalls, 1);
      expect(env.server.putCalls, 2);
    });

    test('upload_expired (410) reserves a new upload for the same ciphertext',
        () async {
      final env = await setupService();
      final src = await makeSourceFile('expup.bin', 1024);
      final msgId = await env.service.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'expup.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final origPath = (await env.party.repo.attachment(msgId))!.localPath;
      env.server.failFirstCompleteWithUploadExpired = true;
      final committed = await env.service.uploadAndCommit(msgId);
      expect(committed.attachmentId, isNotNull);
      expect(committed.localPath, origPath);
      expect(env.server.createUploadCalls, 2);
    });

    test('413 attachment_too_large and 507 quota_exceeded mark failed', () async {
      final env = await setupService();
      final src = await makeSourceFile('q.bin', 1024);

      env.server.createUploadErrorCode = (413, 'attachment_too_large');
      final m1 = await env.service.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'q.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await expectLater(
        env.service.uploadAndCommit(m1),
        throwsA(isA<ApiException>()
            .having((e) => e.code, 'code', 'attachment_too_large')),
      );
      expect((await env.party.repo.message(m1))!.status, MessageStatus.failed);
      expect((await env.party.repo.attachment(m1))!.errorCode,
          'attachment_too_large');

      env.server.createUploadErrorCode = (507, 'quota_exceeded');
      final m2 = await env.service.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'q.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await expectLater(
        env.service.uploadAndCommit(m2),
        throwsA(
            isA<ApiException>().having((e) => e.code, 'code', 'quota_exceeded')),
      );
      expect((await env.party.repo.message(m2))!.status, MessageStatus.failed);
      expect((await env.party.repo.attachment(m2))!.errorCode, 'quota_exceeded');
    });

    test('restart mid-upload resumes from persisted state without duplicate message',
        () async {
      final env = await setupService();
      final src = await makeSourceFile('resume.bin', 2048);
      final msgId = await env.service.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'resume.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );

      env.server.failFirstPutWithNetwork = true;
      await expectLater(
        env.service.uploadAndCommit(msgId),
        throwsA(isA<NetworkException>()),
      );
      final savedUploadId = (await env.party.repo.attachment(msgId))!.uploadId!;

      // Simulate app restart with a fresh AttachmentService instance over the same DB.
      final restarted = AttachmentService(
        api: env.api,
        repo: env.party.repo,
        guard: ApiGuard(null),
        storage: env.storage,
        blobClient: env.server.client,
      );
      addTearDown(restarted.dispose);

      final pending = await env.party.repo.pendingUploadAttachments();
      expect(pending.map((a) => a.messageId), [msgId]);
      final done = await restarted.uploadAndCommit(msgId);
      expect(done.uploadId, savedUploadId);
      expect(done.attachmentId, isNotNull);
      final allMsgs = await env.party.repo.messages('direct:bob');
      expect(allMsgs, hasLength(1));
    });

    test('cancelUpload stops upload, marks cancelled/failed, and deletes ciphertext',
        () async {
      final env = await setupService();
      final src = await makeSourceFile('cancel.bin', 1024);
      final msgId = await env.service.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'cancel.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final ctName = (await env.party.repo.attachment(msgId))!.localPath!;
      final ctPath = env.storage.resolveCiphertextPath(ctName);
      expect(File(ctPath).existsSync(), isTrue);

      final cancelled = await env.service.cancelUpload(msgId);
      expect(cancelled, isTrue);
      expect(File(ctPath).existsSync(), isFalse);
      expect((await env.party.repo.attachment(msgId))!.transferState,
          AttachmentTransferState.cancelled);
      expect(
          (await env.party.repo.message(msgId))!.status, MessageStatus.failed);
      // Parallel/subsequent upload attempt MUST stay cancelled and never resume.
      await expectLater(
        env.service.uploadAndCommit(msgId),
        throwsA(isA<AttachmentCancelledException>()),
      );
    });

    test('download: expired URL, Range resume, attachment_expired, disk full, corrupted',
        () async {
      final env = await setupService();
      final src = await makeSourceFile('dl.bin', 10000);
      final srcBytes = await src.readAsBytes();
      final upId = await env.service.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'dl.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final committed = await env.service.uploadAndCommit(upId);

      Future<String> insertIncomingAtt(String id) async {
        final rec = AttachmentRecord(
          messageId: id,
          conversationId: 'direct:bob',
          outgoing: false,
          attachmentId: committed.attachmentId,
          key: committed.key,
          digest: committed.digest,
          size: committed.size,
          paddedSize: committed.paddedSize,
          ciphertextSize: committed.ciphertextSize,
          name: 'dl.bin',
          mime: 'application/octet-stream',
          kind: AttachmentKind.file,
          transferState: AttachmentTransferState.remote,
          createdAt: DateTime.now(),
        );
        await env.party.repo.write((w) async {
          await env.party.repo.insertIncoming(
            w,
            ChatMessage(
              id: id,
              conversationId: 'direct:bob',
              senderUserId: 'bob',
              outgoing: false,
              body: '',
              sentAt: DateTime.now(),
              status: MessageStatus.received,
            ),
          );
          await env.party.repo.saveAttachment(w, rec);
        });
        return id;
      }

      // 1. Expired download URL (403) -> retries with fresh URL and succeeds.
      final d1 = await insertIncomingAtt('in-1');
      env.server.failFirstGetWith403 = true;
      final res1 = await env.service.download(d1);
      expect(res1.transferState, AttachmentTransferState.downloaded);
      final dec1 = await env.service.decryptToPreview(d1);
      expect(await dec1.readAsBytes(), srcBytes);
      await env.storage.deletePreviewFile(dec1.path);

      // 2. Network interruption mid-download -> Range resume finishes from offset.
      final d2 = await insertIncomingAtt('in-2');
      env.server.truncateFirstGetAtBytes = 200;
      await expectLater(
        env.service.download(d2),
        throwsA(isA<NetworkException>()),
      );
      final partRec = (await env.party.repo.attachment(d2))!;
      expect(partRec.transferState, AttachmentTransferState.failed);
      expect(partRec.bytesTransferred, 200);
      final res2 = await env.service.download(d2);
      expect(res2.transferState, AttachmentTransferState.downloaded);
      expect(env.server.lastRangeHeader, 'bytes=200-');
      final dec2 = await env.service.decryptToPreview(d2);
      expect(await dec2.readAsBytes(), srcBytes);
      await env.storage.deletePreviewFile(dec2.path);

      // 3. Disk full error on write -> failed with disk_full, retryable.
      var failDisk = true;
      final diskSvc = AttachmentService(
        api: env.api,
        repo: env.party.repo,
        guard: ApiGuard(null),
        storage: env.storage,
        blobClient: env.server.client,
        onWriteChunkForTest: (_) {
          if (failDisk) {
            throw const FileSystemException('No space left on device');
          }
        },
      );
      addTearDown(diskSvc.dispose);
      final d3 = await insertIncomingAtt('in-3');
      await expectLater(
        diskSvc.download(d3),
        throwsA(isA<AttachmentDiskSpaceException>()),
      );
      expect((await env.party.repo.attachment(d3))!.errorCode, 'disk_full');
      failDisk = false;
      final res3 = await diskSvc.download(d3);
      expect(res3.transferState, AttachmentTransferState.downloaded);

      // 4. Corrupted ciphertext -> verification fails, file deleted, state corrupted.
      final d4 = await insertIncomingAtt('in-4');
      env.server.corruptNextGetByte = true;
      await expectLater(
        env.service.download(d4),
        throwsA(isA<AttachmentCorruptedException>()),
      );
      final bad = (await env.party.repo.attachment(d4))!;
      expect(bad.transferState, AttachmentTransferState.corrupted);
      expect(bad.localPath, isNull);
      await expectLater(
        env.service.decryptToPreview(d4),
        throwsA(isA<StateError>()),
      );

      // 5. attachment_expired (410) -> permanent expired state.
      final d5 = await insertIncomingAtt('in-5');
      env.server.failDownloadWithExpired = true;
      final res5 = await env.service.download(d5);
      expect(res5.transferState, AttachmentTransferState.expired);
      expect(res5.errorCode, 'attachment_expired');
    });

    test('deleteMessage removes ciphertext and startupCleanup removes orphans',
        () async {
      final env = await setupService();
      final src = await makeSourceFile('del.bin', 512);
      final msgId = await env.service.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'del.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final ctName = (await env.party.repo.attachment(msgId))!.localPath!;
      final ctPath = env.storage.resolveCiphertextPath(ctName);
      final orphan = File('${env.storage.ciphertextDir.path}/orphan.enc');
      await orphan.writeAsBytes([1, 2, 3]);
      final preview = File('${env.storage.previewCacheDir.path}/temp.jpg');
      await preview.writeAsBytes([4, 5, 6]);

      // Default 1h minAge protects freshly created files from racing cleanup.
      await env.service.startupCleanup();
      expect(orphan.existsSync(), isTrue);
      expect(preview.existsSync(), isFalse);

      // With minAge = 0 (or after >1h), the unreferenced orphan is removed.
      await env.service.startupCleanup(orphanMinAge: Duration.zero);
      expect(orphan.existsSync(), isFalse);
      expect(File(ctPath).existsSync(), isTrue);

      await env.service.deleteMessage(msgId);
      expect(File(ctPath).existsSync(), isFalse);
      expect(await env.party.repo.message(msgId), isNull);
    });
  });

  // ----------------------------------------- Full Messenger flows (1:1, group, held>30d, Ф-18)
  group('Messenger attachment flows', () {
    test('envelope carries attachment_ids only after complete, outbox retry reuses bytes, held >30d re-uploads',
        () async {
      var now = DateTime.utc(2026, 12, 1, 12, 0);
      final alice = Party('alice', 'dev-a', '${tmp.path}/m_alice');
      final bob = Party('bob', 'dev-b', '${tmp.path}/m_bob');
      await alice.init();
      await bob.init();
      addTearDown(alice.close);
      addTearDown(bob.close);
      await alice.addContact(bob);

      final server = _FakeAttachmentServer(
        clock: () => now,
        claimFor: (_) => bob.claimResponse(),
      );
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
        clock: () => now,
      )..restore(_validTokens('alice', 'dev-a', clock: () => now));
      final storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/m_att',
        cacheDirectory: '${tmp.path}/m_cache',
      );
      final m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: 'alice',
        deviceId: 'dev-a',
        attachmentStorage: storage,
        clock: () => now,
      );
      addTearDown(m.dispose);

      final src = File('${tmp.path}/hello.txt');
      await src.writeAsString('hello attachment');

      // 1. Normal send: complete happens before envelope; outbox retry sends same ciphertext + attachment_ids.
      server.failFirstEnvelopeWithInternal = true;
      final msgId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'hello.txt',
        mime: 'text/plain',
        kind: AttachmentKind.file,
      );
      await m.flushOutbox();
      expect((await alice.repo.message(msgId))!.status, MessageStatus.pending);
      await m.flushOutbox();
      expect((await alice.repo.message(msgId))!.status, MessageStatus.sent);
      expect(server.sentEnvelopes, hasLength(2));
      expect(server.sentEnvelopes[0]['client_message_id'],
          server.sentEnvelopes[1]['client_message_id']);
      expect(server.sentEnvelopes[0]['messages'],
          server.sentEnvelopes[1]['messages']);
      expect(server.sentEnvelopes[0]['attachment_ids'],
          [server.lastCommittedAttachmentId]);

      // 2. Held > 30 days (blocked waiting for key confirmation): re-uploads before encrypting!
      final newKey = Uint8List.fromList(List.filled(33, 42));
      await alice.repo.upsertContact({
        'user_id': 'bob',
        'display_name': 'bob',
        'devices': [
          {'device_id': 'dev-b2', 'identity_key': base64Encode(newKey)}
        ],
      });
      final heldId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'held.txt',
        mime: 'text/plain',
        kind: AttachmentKind.file,
      );
      expect((await alice.repo.message(heldId))!.status, MessageStatus.blocked);
      final oldAttId = (await alice.repo.attachment(heldId))!.attachmentId!;

      // Advance clock 31 days -> old attachment expired!
      now = now.add(const Duration(days: 31));
      // Bob moves back to original key or Alice confirms; simulate confirming bob's original key
      // by restoring bob's device and confirming.
      final bob2 = Party('bob', 'dev-b2', '${tmp.path}/m_bob2');
      await bob2.init();
      addTearDown(bob2.close);
      await alice.repo.upsertContact({
        'user_id': 'bob',
        'display_name': 'bob',
        'devices': [
          {
            'device_id': 'dev-b2',
            'identity_key': base64Encode(bob2.keys.identityPublicKey),
          }
        ],
      });
      server.claimFor = (_) => bob2.claimResponse();
      final seen = (await alice.repo.contact('bob'))!;
      await m.confirmKeyChange('bob', seen: seen);
      await m.trustWorkDone;
      await m.waitForBackgroundUploads();

      expect((await alice.repo.message(heldId))!.status, MessageStatus.sent);
      final newAttId = (await alice.repo.attachment(heldId))!.attachmentId!;
      expect(newAttId, isNot(oldAttId));
      final lastEnv = server.sentEnvelopes.last;
      expect(lastEnv['attachment_ids'], [newAttId]);
    });

    test('group stale_group_version does NOT re-upload attachment', () async {
      final alice = Party('alice', 'dev-a', '${tmp.path}/g_alice');
      await alice.init();
      addTearDown(alice.close);

      const gid = '33333333-3333-4333-8333-333333333333';
      var groupVersion = 1;
      final server = _FakeAttachmentServer(
        groupStateFor: (_) => {
          'group': {
            'group_id': gid,
            'version': groupVersion,
            'owner_id': 'alice',
            'closed': false,
            'my_role': 'owner',
            'members': [
              {
                'user_id': 'alice',
                'display_name': 'Alice',
                'role': 'owner',
                'joined_version': 0,
                'devices': [
                  {
                    'device_id': 'dev-a',
                    'identity_key': base64Encode(alice.keys.identityPublicKey),
                  }
                ],
              }
            ],
          },
          'events': const [],
          'has_more': false,
        },
      );
      server.failFirstGroupMsgWithStale = () {
        groupVersion = 2;
      };

      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
      )..restore(_validTokens('alice', 'dev-a'));
      final storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/g_att',
        cacheDirectory: '${tmp.path}/g_cache',
      );
      final m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: 'alice',
        deviceId: 'dev-a',
        attachmentStorage: storage,
      );
      addTearDown(m.dispose);

      await m.syncGroupState(gid);
      final src = File('${tmp.path}/group.bin');
      await src.writeAsBytes([10, 20, 30, 40]);

      final msgId = await m.sendGroupAttachment(
        gid,
        sourcePath: src.path,
        originalName: 'group.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      await m.flushOutbox();

      expect((await alice.repo.message(msgId))!.status, MessageStatus.sent);
      // Upload happened ONLY ONCE despite stale_group_version re-encryption!
      expect(server.createUploadCalls, 1);
      expect(server.putCalls, 1);
      expect(server.completeCalls, 1);
      expect(server.sentGroupMessages, hasLength(2));
      expect(server.sentGroupMessages[0]['group_version'], 1);
      expect(server.sentGroupMessages[1]['group_version'], 2);
      expect(server.sentGroupMessages[0]['attachment_ids'],
          server.sentGroupMessages[1]['attachment_ids']);
    });

    test('deferred envelope (Ф-18) with attachment opens after key confirmation',
        () async {
      final aliceOld = Party('alice', 'dev-a1', '${tmp.path}/d_a1');
      final aliceNew = Party('alice', 'dev-a2', '${tmp.path}/d_a2');
      final bob = Party('bob', 'dev-b', '${tmp.path}/d_b');
      await aliceOld.init();
      await aliceNew.init();
      await bob.init();
      addTearDown(aliceOld.close);
      addTearDown(aliceNew.close);
      addTearDown(bob.close);

      // Bob trusts aliceOld; server now reports aliceNew.
      await bob.addContact(aliceOld);
      await bob.addContact(aliceNew);
      expect((await bob.repo.contact('alice'))!.keyChanged, isTrue);

      await aliceNew.addContact(bob);
      final server = _FakeAttachmentServer(
        claimFor: (_) => bob.claimResponse(),
      );
      final apiA = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
      )..restore(_validTokens('alice', 'dev-a2'));
      final storageA = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/d_att_a',
        cacheDirectory: '${tmp.path}/d_cache_a',
      );
      final mA = Messenger(
        api: apiA,
        repo: aliceNew.repo,
        store: aliceNew.store,
        userId: 'alice',
        deviceId: 'dev-a2',
        attachmentStorage: storageA,
      );
      addTearDown(mA.dispose);

      final src = File('${tmp.path}/secret.txt');
      await src.writeAsString('deferred attachment payload');
      final msgId = await mA.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'secret.txt',
        mime: 'text/plain',
        kind: AttachmentKind.file,
        caption: 'under new key',
      );
      await mA.flushOutbox();

      final sent = server.sentEnvelopes.single;
      final copy = (sent['messages'] as List).single as Map<String, dynamic>;
      server.inboxEnvelopes.add({
        'envelope_id': const Uuid().v4(),
        'kind': 'direct',
        'version': 2,
        'sender_user_id': 'alice',
        'sender_device_id': 'dev-a2',
        'message_id': const Uuid().v4(),
        'ciphertext': copy['ciphertext'],
        'accepted_at': DateTime.now().toUtc().toIso8601String(),
      });

      final apiB = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
      )..restore(_validTokens('bob', 'dev-b'));
      final storageB = await AttachmentStorage.open(
        userId: 'bob',
        baseDirectory: '${tmp.path}/d_att_b',
        cacheDirectory: '${tmp.path}/d_cache_b',
      );
      final mB = Messenger(
        api: apiB,
        repo: bob.repo,
        store: bob.store,
        userId: 'bob',
        deviceId: 'dev-b',
        attachmentStorage: storageB,
      );
      addTearDown(mB.dispose);

      // Before confirmation: envelope is deferred, not yet visible.
      expect(await mB.fetchInbox(), 0);
      expect(await bob.repo.message(msgId), isNull);

      // Confirm aliceNew's key: deferred envelope opens and stores attachment!
      final seen = (await bob.repo.contact('alice'))!;
      await mB.confirmKeyChange('alice', seen: seen);
      await mB.trustWorkDone;

      final opened = await bob.repo.message(msgId);
      expect(opened, isNotNull);
      expect(opened!.body, 'under new key');
      expect(opened.attachment, isNotNull);
      expect(opened.attachment!.name, 'secret.txt');

      final dl = await mB.downloadAttachment(msgId);
      expect(dl.transferState, AttachmentTransferState.downloaded);
      final plain = await mB.decryptAttachmentToPreview(msgId);
      expect(await plain.readAsString(), 'deferred attachment payload');
    });

    // ---- Regression tests for independent review findings ----

    test('iOS container relocation: relative paths survive base directory move',
        () async {
      final baseA = '${tmp.path}/container_v1';
      final baseB = '${tmp.path}/container_v2';
      final kv = MemoryStore();
      final dbA = await AppDb.open(
          userId: 'u1', secrets: kv, opener: ffiOpener, directory: baseA);
      final repoA = ChatRepository(dbA.db);
      final storageA = await AttachmentStorage.open(
          userId: 'u1', baseDirectory: baseA, cacheDirectory: '${tmp.path}/c1');
      final server = _FakeAttachmentServer();
      final api = ApiClient(
          baseUrl: 'https://api.test',
          httpClient: server.client,
          onTokens: (_) async {})
        ..restore(_validTokens('u1', 'd1'));
      final svcA = AttachmentService(
          api: api, repo: repoA, guard: ApiGuard(null), storage: storageA);

      final src = File('${tmp.path}/reloc.txt');
      await src.writeAsString('survives iOS update');
      final msgId = await svcA.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'reloc.txt',
        mime: 'text/plain',
        kind: AttachmentKind.file,
        cleanupPickerTempCopy: false,
      );
      final storedPath = (await repoA.attachment(msgId))!.localPath!;
      // Stored path is strictly relative (no directory separators).
      expect(storedPath.contains('/'), isFalse);
      expect(storedPath.contains(r'\'), isFalse);

      svcA.dispose();
      await repoA.dispose();
      await dbA.close();

      // Simulate iOS moving the entire app container from baseA to baseB.
      await Directory(baseA).rename(baseB);

      final dbB = await AppDb.open(
          userId: 'u1', secrets: kv, opener: ffiOpener, directory: baseB);
      addTearDown(dbB.close);
      final repoB = ChatRepository(dbB.db);
      addTearDown(repoB.dispose);
      final storageB = await AttachmentStorage.open(
          userId: 'u1', baseDirectory: baseB, cacheDirectory: '${tmp.path}/c2');
      final svcB = AttachmentService(
          api: api, repo: repoB, guard: ApiGuard(null), storage: storageB);
      addTearDown(svcB.dispose);

      // Relative path is preserved across container relocation.
      expect((await repoB.attachment(msgId))!.localPath, storedPath);

      // Startup orphan cleanup (even with minAge = 0) MUST keep the file!
      await svcB.startupCleanup(orphanMinAge: Duration.zero);
      final dec = await svcB.decryptToPreview(msgId);
      expect(await dec.readAsString(), 'survives iOS update');
    });

    test('held committed attachment does NOT double-send after restart (Blocker #2)',
        () async {
      final alice = Party('alice', 'dev-a', '${tmp.path}/dup_a');
      final bob = Party('bob', 'dev-b', '${tmp.path}/dup_b');
      await alice.init();
      await bob.init();
      addTearDown(alice.close);
      addTearDown(bob.close);

      // Bob initially has NO device -> attachment commits, message stays unreachable.
      await alice.repo.upsertContact({
        'user_id': 'bob',
        'display_name': 'Bob',
        'devices': const [],
      });

      final server = _FakeAttachmentServer(
        claimFor: (_) => bob.claimResponse(),
      );
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
      )..restore(_validTokens('alice', 'dev-a'));
      final storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/dup_att',
        cacheDirectory: '${tmp.path}/dup_cache',
      );
      final m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: 'alice',
        deviceId: 'dev-a',
        attachmentStorage: storage,
      );
      addTearDown(m.dispose);

      final src = File('${tmp.path}/once.txt');
      await src.writeAsString('send exactly once');
      final msgId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'once.txt',
        mime: 'text/plain',
        kind: AttachmentKind.file,
      );
      expect((await alice.repo.message(msgId))!.status, MessageStatus.unreachable);
      expect((await alice.repo.attachment(msgId))!.transferState,
          AttachmentTransferState.committed);

      // Bob registers a device; simulate app restart calling resumePendingTransfers().
      await alice.addContact(bob);
      await m.resumePendingTransfers();

      // MUST have at most 1 outbox row (not 2!) and send exactly 1 envelope.
      final ob = await alice.repo.outbox();
      expect(ob.where((e) => e.messageId == msgId), hasLength(1));
      await m.flushOutbox();
      expect(server.sentEnvelopes, hasLength(1));
      expect((await alice.repo.message(msgId))!.status, MessageStatus.sent);
      // Already sent -> no longer listed as pending upload.
      expect(await alice.repo.pendingUploadAttachments(), isEmpty);
    });

    test('group attachment with null attachment_id NEVER degrades to plain group_text',
        () async {
      final alice = Party('alice', 'dev-a', '${tmp.path}/gtxt_a');
      await alice.init();
      addTearDown(alice.close);

      const gid = '44444444-4444-4444-8444-444444444444';
      var groupVersion = 1;
      final server = _FakeAttachmentServer(
        groupStateFor: (_) => {
          'group': {
            'group_id': gid,
            'version': groupVersion,
            'owner_id': 'alice',
            'closed': false,
            'my_role': 'owner',
            'members': [
              {
                'user_id': 'alice',
                'display_name': 'Alice',
                'role': 'owner',
                'joined_version': 0,
                'devices': [
                  {
                    'device_id': 'dev-a',
                    'identity_key': base64Encode(alice.keys.identityPublicKey),
                  }
                ],
              }
            ],
          },
          'events': const [],
          'has_more': false,
        },
      );
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
      )..restore(_validTokens('alice', 'dev-a'));
      final storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/gtxt_att',
        cacheDirectory: '${tmp.path}/gtxt_cache',
      );
      final m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: 'alice',
        deviceId: 'dev-a',
        attachmentStorage: storage,
      );
      addTearDown(m.dispose);

      await m.syncGroupState(gid);
      final src = File('${tmp.path}/gcap.bin');
      await src.writeAsBytes([1, 2, 3, 4]);
      final msgId = await m.sendGroupAttachment(
        gid,
        sourcePath: src.path,
        originalName: 'gcap.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
        caption: 'only caption must not go alone',
      );
      // Simulate attachment_id cleared (e.g. failed re-upload) before stale_group_version.
      await alice.repo.updateAttachment(msgId, {'attachment_id': null});
      server.failFirstGroupMsgWithStale = () => groupVersion = 2;

      await m.flushOutbox();
      expect((await alice.repo.message(msgId))!.status, MessageStatus.sent);
      // The re-encrypted message MUST carry attachment_ids (re-uploaded), never plain text!
      expect(server.sentGroupMessages.last['attachment_ids'], isNotEmpty);
    });

    test('cancelUpload refuses once queued in outbox', () async {
      final alice = Party('alice', 'dev-a', '${tmp.path}/can_a');
      final bob = Party('bob', 'dev-b', '${tmp.path}/can_b');
      await alice.init();
      await bob.init();
      addTearDown(alice.close);
      addTearDown(bob.close);
      await alice.addContact(bob);

      final server = _FakeAttachmentServer(claimFor: (_) => bob.claimResponse());
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
      )..restore(_validTokens('alice', 'dev-a'));
      final storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/can_att',
        cacheDirectory: '${tmp.path}/can_cache',
      );
      final m = Messenger(
        api: api,
        repo: alice.repo,
        store: alice.store,
        userId: 'alice',
        deviceId: 'dev-a',
        attachmentStorage: storage,
      );
      addTearDown(m.dispose);

      final src = File('${tmp.path}/queued.txt');
      await src.writeAsString('already queued');
      final msgId = await m.sendAttachment(
        'bob',
        sourcePath: src.path,
        originalName: 'queued.txt',
        mime: 'text/plain',
        kind: AttachmentKind.file,
      );
      // Already in outbox (or sent): cancelUpload MUST return false and keep ciphertext.
      expect(await m.cancelAttachmentUpload(msgId), isFalse);
      final att = (await alice.repo.attachment(msgId))!;
      expect(att.transferState, AttachmentTransferState.done);
      expect(File(storage.resolveCiphertextPath(att.localPath!)).existsSync(),
          isTrue);

      // Reverse direction: cancelUpload wins BEFORE enqueue (e.g. cancelled
      // while upload is in progress before finishAttachmentSend enqueues).
      final src2 = File('${tmp.path}/race_cancel.txt');
      await src2.writeAsString('cancelled before enqueue');
      final m2 = await m.attachments!.prepareOutgoing(
        conversationId: Conversation.directId('bob'),
        sourcePath: src2.path,
        originalName: 'race_cancel.txt',
        mime: 'text/plain',
        kind: AttachmentKind.file,
      );
      // Cancel in DB directly (simulates concurrent cancelUpload completing
      // while uploadAndCommit is in flight).
      expect(await m.cancelAttachmentUpload(m2), isTrue);
      await expectLater(
        m.messages.finishAttachmentSend('bob', m2),
        throwsA(isA<AttachmentCancelledException>()),
      );
      expect((await alice.repo.outbox()).where((e) => e.messageId == m2),
          isEmpty);
    });

    test('Range resume failure falls back to full download before marking corrupted',
        () async {
      final party = Party('alice', 'dev-a', '${tmp.path}/rng_a');
      await party.init();
      addTearDown(party.close);
      final storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/rng_att',
        cacheDirectory: '${tmp.path}/rng_cache',
      );
      final server = _FakeAttachmentServer();
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
      )..restore(_validTokens('alice', 'dev-a'));
      final svc = AttachmentService(
        api: api,
        repo: party.repo,
        guard: ApiGuard(null),
        storage: storage,
      );
      addTearDown(svc.dispose);

      final src = File('${tmp.path}/rng.bin');
      final bytes = List.generate(4096, (i) => i & 0xFF);
      await src.writeAsBytes(bytes);
      final upId = await svc.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: src.path,
        originalName: 'rng.bin',
        mime: 'application/octet-stream',
        kind: AttachmentKind.file,
      );
      final committed = await svc.uploadAndCommit(upId);

      await party.repo.write((w) async {
        await party.repo.insertIncoming(
          w,
          ChatMessage(
            id: 'in-rng',
            conversationId: 'direct:bob',
            senderUserId: 'bob',
            outgoing: false,
            body: '',
            sentAt: DateTime.now(),
            status: MessageStatus.received,
          ),
        );
        await party.repo.saveAttachment(
          w,
          AttachmentRecord(
            messageId: 'in-rng',
            conversationId: 'direct:bob',
            outgoing: false,
            attachmentId: committed.attachmentId,
            key: committed.key,
            digest: committed.digest,
            size: committed.size,
            paddedSize: committed.paddedSize,
            ciphertextSize: committed.ciphertextSize,
            name: 'rng.bin',
            mime: 'application/octet-stream',
            kind: AttachmentKind.file,
            transferState: AttachmentTransferState.remote,
            createdAt: DateTime.now(),
          ),
        );
      });

      // Interrupt at 200 bytes, then corrupt the Range resume response ONCE:
      // service must discard .part and succeed via full download from 0!
      server.truncateFirstGetAtBytes = 200;
      await expectLater(svc.download('in-rng'), throwsA(isA<NetworkException>()));
      server.corruptNextGetByte = true;
      final res = await svc.download('in-rng');
      expect(res.transferState, AttachmentTransferState.downloaded);
      final dec = await svc.decryptToPreview('in-rng');
      expect(await dec.readAsBytes(), bytes);
    });

    test('open policy whitelists MIME by sanitized extension, blocks APK/HTML/SVG, detects HEIC/TIFF',
        () async {
      expect(AttachmentOpenPolicy.canOpenExternally('invoice.pdf'), isTrue);
      expect(AttachmentOpenPolicy.safeOpenMime('invoice.pdf'), 'application/pdf');
      for (final bad in ['app.apk', 'run.exe', 'index.html', 'pic.svg', 'x.sh']) {
        expect(AttachmentOpenPolicy.canOpenExternally(bad), isFalse, reason: bad);
        expect(AttachmentOpenPolicy.safeOpenMime(bad), isNull, reason: bad);
      }
      expect(AttachmentOpenPolicy.canOpenExternally('data.unknown'), isFalse);
      expect(AttachmentOpenPolicy.safeOpenMime('data.unknown'),
          'application/octet-stream');

      expect(await AttachmentOpenPolicy.isUnstrippedImageFormat('IMG_1.HEIC'),
          isTrue);
      expect(await AttachmentOpenPolicy.isUnstrippedImageFormat('a.avif'), isTrue);
      expect(await AttachmentOpenPolicy.isUnstrippedImageFormat('a.tiff'), isTrue);
      expect(await AttachmentOpenPolicy.isUnstrippedImageFormat('a.jpg'), isFalse);

      // Magic-byte detection even when renamed to .bin
      final heicFile = File('${tmp.path}/renamed.bin');
      await heicFile.writeAsBytes(
          [0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63]);
      expect(
        await AttachmentOpenPolicy.isUnstrippedImageFormat('renamed.bin',
            filePath: heicFile.path),
        isTrue,
      );
    });

    test('ImageSafety rejects 2048x60000 decompression bomb and bounds cacheWidth/cacheHeight',
        () async {
      // Pure dimension check
      final bomb = ImageSafety.checkDimensions(2048, 60000);
      expect(bomb.safe, isFalse);

      final normal = ImageSafety.checkDimensions(4000, 2000);
      expect(normal.safe, isTrue);
      expect(normal.cacheWidth, 2048);
      expect(normal.cacheHeight, 1024);

      // Valid PNG with real CRC32 whose IHDR claims 2048x60000 pixels (~67 bytes).
      final bombPng = File('${tmp.path}/bomb.png');
      await bombPng.writeAsBytes(_buildMinimalPng(2048, 60000));
      final inspected = await ImageSafety.inspect(bombPng.path);
      expect(inspected.safe, isFalse);
      expect(inspected.width, 2048);
      expect(inspected.height, 60000);

      // Positive check: valid small 10x10 PNG passes inspection with exact bounds.
      final smallPng = File('${tmp.path}/small.png');
      await smallPng.writeAsBytes(_buildMinimalPng(10, 10));
      final ok = await ImageSafety.inspect(smallPng.path);
      expect(ok.safe, isTrue);
      expect(ok.width, 10);
      expect(ok.height, 10);
      expect(ok.cacheWidth, 10);
      expect(ok.cacheHeight, 10);
    });

    test('120 CJK ideographs decryptToPreview succeeds without ENAMETOOLONG and picker temp copy + 24h preview TTL are cleaned',
        () async {
      final party = Party('alice', 'dev-a', '${tmp.path}/cjk_a');
      await party.init();
      addTearDown(party.close);
      final storage = await AttachmentStorage.open(
        userId: 'alice',
        baseDirectory: '${tmp.path}/cjk_att',
        cacheDirectory: '${tmp.path}/cjk_cache',
      );
      final server = _FakeAttachmentServer();
      final api = ApiClient(
        baseUrl: 'https://api.test',
        httpClient: server.client,
        onTokens: (_) async {},
      )..restore(_validTokens('alice', 'dev-a'));
      final svc = AttachmentService(
        api: api,
        repo: party.repo,
        guard: ApiGuard(null),
        storage: storage,
      );
      addTearDown(svc.dispose);

      // Source directly inside cacheRoot (where image_picker / file_picker write)
      // -> deleted after prepareOutgoing.
      final pickerCopy = File(p.join(storage.cacheRoot.path, 'image_picker_1.txt'));
      await pickerCopy.parent.create(recursive: true);
      await pickerCopy.writeAsString('cjk payload');

      final msgId = await svc.prepareOutgoing(
        conversationId: 'direct:bob',
        sourcePath: pickerCopy.path,
        originalName: '${'漢' * 120}.txt',
        mime: 'text/plain',
        kind: AttachmentKind.file,
      );
      expect(pickerCopy.existsSync(), isFalse);

      final dec = await svc.decryptToPreview(msgId, useSanitizedName: true);
      expect(await dec.readAsString(), 'cjk payload');
      expect(utf8.encode(p.basename(dec.path)).length,
          lessThanOrEqualTo(FilenameSanitizer.maxUtf8Bytes));

      // 24h preview cache TTL: kept when fresh, removed after >24h.
      final now = DateTime.now();
      await storage.clearExpiredPreviewCache(clock: () => now);
      expect(dec.existsSync(), isTrue);
      await storage.clearExpiredPreviewCache(
        clock: () => now.add(const Duration(hours: 25)),
      );
      expect(dec.existsSync(), isFalse);
    });
  });
}

SessionTokens _validTokens(String userId, String deviceId,
    {DateTime Function()? clock}) {
  final now = (clock ?? DateTime.now)();
  return SessionTokens(
    accessToken: 'tok',
    accessExpiresAt: now.add(const Duration(hours: 1)),
    refreshToken: 'ref',
    refreshExpiresAt: now.add(const Duration(days: 30)),
    userId: userId,
    deviceId: deviceId,
  );
}

class _FakeAttachmentServer {
  _FakeAttachmentServer({
    DateTime Function()? clock,
    this.claimFor,
    this.groupStateFor,
  }) : _now = clock ?? DateTime.now;

  final DateTime Function() _now;
  Map<String, dynamic> Function(String userId)? claimFor;
  Map<String, dynamic> Function(String groupId)? groupStateFor;

  static const _uuid = Uuid();

  final _uploads = <String, _UploadSlot>{};
  final _committed = <String, Uint8List>{};
  final sentEnvelopes = <Map<String, dynamic>>[];
  final sentGroupMessages = <Map<String, dynamic>>[];
  final inboxEnvelopes = <Map<String, dynamic>>[];

  int createUploadCalls = 0;
  int refreshUrlCalls = 0;
  int putCalls = 0;
  int completeCalls = 0;
  String? lastCommittedAttachmentId;
  String? lastRangeHeader;

  bool dropCompleteResponseOnce = false;
  bool failFirstPutWith403 = false;
  bool failFirstPutWithNetwork = false;
  bool failFirstCompleteWithUploadExpired = false;
  (int, String)? createUploadErrorCode;
  bool failFirstGetWith403 = false;
  int? truncateFirstGetAtBytes;
  bool corruptNextGetByte = false;
  bool failDownloadWithExpired = false;
  bool failFirstEnvelopeWithInternal = false;
  void Function()? failFirstGroupMsgWithStale;

  late final http.Client client = MockClient.streaming((req, bodyStream) async {
    final path = req.url.path;
    final method = req.method;

    // Blob PUT
    if (method == 'PUT' && path.startsWith('/blobs/u/')) {
      putCalls++;
      final bytes = await bodyStream.toBytes();
      if (failFirstPutWithNetwork) {
        failFirstPutWithNetwork = false;
        throw const SocketException('connection reset');
      }
      if (failFirstPutWith403) {
        failFirstPutWith403 = false;
        return _jsonStream(403, {'error': {'code': 'signature_invalid'}});
      }
      final uid = path.substring('/blobs/u/'.length);
      final slot = _uploads[uid];
      if (slot == null) {
        return _jsonStream(404, {'error': {'code': 'upload_not_found'}});
      }
      slot.bytes = bytes;
      return http.StreamedResponse(const Stream.empty(), 200);
    }

    // Blob GET (supports Range)
    if (method == 'GET' && path.startsWith('/blobs/o/')) {
      if (failFirstGetWith403) {
        failFirstGetWith403 = false;
        return _jsonStream(403, {'error': {'code': 'signature_invalid'}});
      }
      final aid = path.substring('/blobs/o/'.length);
      var bytes = _committed[aid];
      if (bytes == null) {
        return _jsonStream(404, {'error': {'code': 'attachment_not_found'}});
      }
      if (corruptNextGetByte) {
        corruptNextGetByte = false;
        bytes = Uint8List.fromList(bytes);
        bytes[bytes.length - 1] ^= 0xFF;
      }
      final range = req.headers['Range'] ?? req.headers['range'];
      lastRangeHeader = range;
      var start = 0;
      var status = 200;
      if (range != null && range.startsWith('bytes=')) {
        final spec = range.substring('bytes='.length).split('-').first;
        start = int.parse(spec);
        status = 206;
      }
      final slice = Uint8List.sublistView(bytes, start);
      final respHeaders = <String, String>{
        if (status == 206)
          'content-range': 'bytes $start-${bytes.length - 1}/${bytes.length}',
      };
      if (truncateFirstGetAtBytes != null) {
        final cut = truncateFirstGetAtBytes!;
        truncateFirstGetAtBytes = null;
        final controller = StreamController<List<int>>();
        controller.add(slice.sublist(0, cut));
        controller.addError(const SocketException('dropped mid-download'));
        unawaited(controller.close());
        return http.StreamedResponse(controller.stream, status,
            headers: respHeaders);
      }
      return http.StreamedResponse(Stream.value(slice), status,
          contentLength: slice.length, headers: respHeaders);
    }

    final reqBodyText = utf8.decode(await bodyStream.toBytes());
    final reqJson = reqBodyText.isEmpty
        ? <String, dynamic>{}
        : (jsonDecode(reqBodyText) as Map).cast<String, dynamic>();

    // POST /v1/attachments/uploads
    if (method == 'POST' && path == '/v1/attachments/uploads') {
      createUploadCalls++;
      if (createUploadErrorCode != null) {
        final (st, code) = createUploadErrorCode!;
        createUploadErrorCode = null;
        return _jsonStream(st, {'error': {'code': code, 'message': code}});
      }
      final uid = _uuid.v4();
      final aid = _uuid.v4();
      final size = reqJson['size'] as int;
      final now = _now();
      _uploads[uid] = _UploadSlot(uid, aid, size);
      return _jsonStream(201, {
        'upload_id': uid,
        'upload_url': 'https://api.test/blobs/u/$uid',
        'upload_method': 'PUT',
        'upload_headers': {'Content-Type': 'application/octet-stream'},
        'url_expires_at': now.add(const Duration(hours: 1)).toUtc().toIso8601String(),
        'upload_expires_at': now.add(const Duration(hours: 24)).toUtc().toIso8601String(),
        'size': size,
      });
    }

    // POST /v1/attachments/uploads/{id}/url
    if (method == 'POST' &&
        path.startsWith('/v1/attachments/uploads/') &&
        path.endsWith('/url')) {
      refreshUrlCalls++;
      final uid = path.split('/')[4];
      final slot = _uploads[uid];
      if (slot == null) {
        return _jsonStream(404, {'error': {'code': 'upload_not_found'}});
      }
      final now = _now();
      return _jsonStream(200, {
        'upload_id': uid,
        'upload_url': 'https://api.test/blobs/u/$uid',
        'upload_method': 'PUT',
        'upload_headers': {'Content-Type': 'application/octet-stream'},
        'url_expires_at': now.add(const Duration(hours: 1)).toUtc().toIso8601String(),
        'upload_expires_at': now.add(const Duration(hours: 24)).toUtc().toIso8601String(),
        'size': slot.size,
      });
    }

    // POST /v1/attachments/uploads/{id}/complete
    if (method == 'POST' &&
        path.startsWith('/v1/attachments/uploads/') &&
        path.endsWith('/complete')) {
      completeCalls++;
      if (failFirstCompleteWithUploadExpired) {
        failFirstCompleteWithUploadExpired = false;
        return _jsonStream(410, {'error': {'code': 'upload_expired'}});
      }
      final uid = path.split('/')[4];
      final slot = _uploads[uid];
      if (slot == null) {
        return _jsonStream(404, {'error': {'code': 'upload_not_found'}});
      }
      if (!slot.committed) {
        if (slot.bytes == null || slot.bytes!.length != slot.size) {
          return _jsonStream(409, {'error': {'code': 'upload_incomplete'}});
        }
        slot.committed = true;
        slot.expiresAt = _now().add(const Duration(days: 30)).toUtc();
        _committed[slot.attachmentId] = slot.bytes!;
        lastCommittedAttachmentId = slot.attachmentId;
      }
      if (dropCompleteResponseOnce) {
        dropCompleteResponseOnce = false;
        throw const SocketException('lost complete response');
      }
      return _jsonStream(200, {
        'attachment_id': slot.attachmentId,
        'size': slot.size,
        'expires_at': slot.expiresAt!.toIso8601String(),
      });
    }

    // POST /v1/attachments/{id}/download
    if (method == 'POST' &&
        path.startsWith('/v1/attachments/') &&
        path.endsWith('/download')) {
      if (failDownloadWithExpired) {
        failDownloadWithExpired = false;
        return _jsonStream(410, {'error': {'code': 'attachment_expired'}});
      }
      final aid = path.split('/')[3];
      final bytes = _committed[aid];
      if (bytes == null) {
        return _jsonStream(404, {'error': {'code': 'attachment_not_found'}});
      }
      final now = _now();
      return _jsonStream(200, {
        'download_url': 'https://api.test/blobs/o/$aid',
        'url_expires_at': now.add(const Duration(minutes: 10)).toUtc().toIso8601String(),
        'size': bytes.length,
        'expires_at': now.add(const Duration(days: 30)).toUtc().toIso8601String(),
      });
    }

    // POST /v1/session/refresh
    if (method == 'POST' && path == '/v1/session/refresh') {
      final now = _now();
      return _jsonStream(200, {
        'access_token': 'tok-refreshed',
        'access_expires_at':
            now.add(const Duration(hours: 1)).toUtc().toIso8601String(),
        'refresh_token': 'ref-refreshed',
        'refresh_expires_at':
            now.add(const Duration(days: 30)).toUtc().toIso8601String(),
        'user_id': 'alice',
        'device_id': 'dev-a',
      });
    }

    // POST /v1/keys/claim
    if (method == 'POST' && path == '/v1/keys/claim') {
      final uid = reqJson['user_id'] as String;
      return _jsonStream(200, claimFor!(uid));
    }

    // POST /v1/envelopes
    if (method == 'POST' && path == '/v1/envelopes') {
      sentEnvelopes.add(reqJson);
      if (failFirstEnvelopeWithInternal) {
        failFirstEnvelopeWithInternal = false;
        return _jsonStream(500, {'error': {'code': 'internal'}});
      }
      return _jsonStream(201, {
        'message_id': _uuid.v4(),
        'accepted_at': _now().toUtc().toIso8601String(),
        'envelopes': const [],
      });
    }

    // GET /v1/groups/{id}/state
    if (method == 'GET' && path.startsWith('/v1/groups/') && path.endsWith('/state')) {
      final gid = path.split('/')[3];
      return _jsonStream(200, groupStateFor!(gid));
    }

    // POST /v1/groups/{id}/messages
    if (method == 'POST' &&
        path.startsWith('/v1/groups/') &&
        path.endsWith('/messages')) {
      sentGroupMessages.add(reqJson);
      if (failFirstGroupMsgWithStale != null) {
        final cb = failFirstGroupMsgWithStale!;
        failFirstGroupMsgWithStale = null;
        cb();
        return _jsonStream(409, {'error': {'code': 'stale_group_version'}});
      }
      return _jsonStream(201, {
        'message_id': _uuid.v4(),
        'accepted_at': _now().toUtc().toIso8601String(),
        'recipients': 1,
        'undelivered_user_ids': const [],
      });
    }

    // GET /v1/inbox
    if (method == 'GET' && path == '/v1/blocks') {
      return _jsonStream(200, {'blocks': []});
    }
    if (method == 'GET' && path == '/v1/inbox') {
      return _jsonStream(200, {
        'envelopes': List<Map<String, dynamic>>.from(inboxEnvelopes),
        'has_more': false,
      });
    }

    // POST /v1/inbox/ack
    if (method == 'POST' && path == '/v1/inbox/ack') {
      final ids = (reqJson['envelope_ids'] as List).cast<String>().toSet();
      inboxEnvelopes.removeWhere((e) => ids.contains(e['envelope_id']));
      return _jsonStream(200, {'acked': ids.length});
    }

    // GET /v1/contacts/{id}
    if (method == 'GET' && path.startsWith('/v1/contacts/')) {
      return _jsonStream(404, {'error': {'code': 'not_found'}});
    }

    return _jsonStream(404, {'error': {'code': 'not_found', 'message': path}});
  });

  static http.StreamedResponse _jsonStream(int status, Map<String, Object?> body) {
    final bytes = utf8.encode(jsonEncode(body));
    return http.StreamedResponse(
      Stream.value(bytes),
      status,
      contentLength: bytes.length,
      headers: {'content-type': 'application/json'},
    );
  }
}

class _UploadSlot {
  _UploadSlot(this.uploadId, this.attachmentId, this.size);
  final String uploadId;
  final String attachmentId;
  final int size;
  Uint8List? bytes;
  bool committed = false;
  DateTime? expiresAt;
}

/// Builds a structurally valid PNG with real IEEE CRC-32 checksums.
/// For small images (`width * height <= 1024`), encodes real RGB scanlines;
/// for decompression-bomb headers (e.g. 2048x60000), emits a tiny valid zlib
/// stream since header inspection (`ui.ImageDescriptor.encoded`) only reads IHDR.
Uint8List _buildMinimalPng(int width, int height) {
  final out = BytesBuilder(copy: false);
  out.add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

  final ihdr = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8) // bit depth
    ..setUint8(9, 2) // color type: truecolor RGB
    ..setUint8(10, 0) // compression
    ..setUint8(11, 0) // filter
    ..setUint8(12, 0); // interlace
  _addPngChunk(out, 'IHDR', ihdr.buffer.asUint8List());

  final raw = (width * height <= 1024)
      ? Uint8List((1 + width * 3) * height)
      : Uint8List(0);
  final idat = Uint8List.fromList(ZLibCodec().encode(raw));
  _addPngChunk(out, 'IDAT', idat);
  _addPngChunk(out, 'IEND', Uint8List(0));
  return out.toBytes();
}

void _addPngChunk(BytesBuilder out, String type, Uint8List data) {
  final typeBytes = ascii.encode(type);
  final len = ByteData(4)..setUint32(0, data.length);
  out.add(len.buffer.asUint8List());
  out.add(typeBytes);
  out.add(data);
  final crcInput = Uint8List(typeBytes.length + data.length)
    ..setAll(0, typeBytes)
    ..setAll(typeBytes.length, data);
  final crc = ByteData(4)..setUint32(0, _crc32(crcInput));
  out.add(crc.buffer.asUint8List());
}

int _crc32(Uint8List bytes) {
  var crc = 0xFFFFFFFF;
  for (final b in bytes) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      if ((crc & 1) != 0) {
        crc = (crc >>> 1) ^ 0xEDB88320;
      } else {
        crc = crc >>> 1;
      }
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
