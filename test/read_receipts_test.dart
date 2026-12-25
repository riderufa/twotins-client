import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/crypto/device_keys.dart';
import 'package:messenger/crypto/signal_store.dart';
import 'package:messenger/storage/app_db.dart';
import 'package:messenger/storage/secure_store.dart';

import 'support/messages.dart';
import 'support/test_db.dart';

void main() {
  late Directory tmp;
  late AppDb db;
  late ChatRepository repo;
  late MemoryStore kv;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('read_receipts_test');
    kv = MemoryStore();
    db = await AppDb.open(
      userId: 'u1',
      secrets: kv,
      opener: ffiOpener,
      directory: tmp.path,
    );
    repo = ChatRepository(db.db);
  });

  tearDown(() async {
    await repo.dispose();
    await db.close();
    await tmp.delete(recursive: true);
  });

  test('markIncomingRead and markOutgoingRead handle 450 IDs via chunking',
      () async {
    final now = DateTime.now();
    final incomingIds = <String>[];
    final outgoingIds = <String>[];
    const conv = 'direct:peer-1';
    ChatMessage msg(String id, bool outgoing, int i) => ChatMessage(
          id: id,
          conversationId: conv,
          senderUserId: outgoing ? null : 'peer-1',
          outgoing: outgoing,
          body: id,
          sentAt: now.add(Duration(milliseconds: i)),
          status: outgoing ? MessageStatus.sent : MessageStatus.received,
        );
    await repo.write((w) async {
      await repo.ensureDirect(w, 'peer-1');
      for (var i = 0; i < 450; i++) {
        incomingIds.add('in-$i');
        outgoingIds.add('out-$i');
        await repo.insertIncoming(w, msg('in-$i', false, i));
        await repo.saveOutgoing(w, msg('out-$i', true, i));
      }
    });
    expect((await repo.chat(conv)), isNull); // not a contact: not listed
    Future<Object?> unread() async => (await db.db.rawQuery(
            'SELECT unread_count FROM conversations WHERE id = ?', [conv]))
        .single['unread_count'];
    expect(await unread(), 450);

    await repo.markIncomingRead(conv, incomingIds, now);
    expect(await repo.unreadIncomingIds(conv), isEmpty);
    expect(await unread(), 0);

    final updated = await repo.write(
        (w) => repo.markOutgoingRead(w, conv, outgoingIds, now));
    expect(updated, 450);

    final msgs = await repo.messages(conv, limit: 1000);
    expect(msgs.where((m) => m.outgoing && m.status == MessageStatus.read).length,
        450);
    expect(msgs.where((m) => !m.outgoing && m.readAt != null).length, 450);
  });

  test('finishOutbox(sent) does not downgrade MessageStatus.read', () async {
    final now = DateTime.now();
    await addMessage(repo,
        peer: 'peer-1',
        id: 'm-1',
        outgoing: true,
        sentAt: now,
        status: MessageStatus.read,
        readAt: now);
    await db.db.insert('outbox', {
      'client_message_id': 'cmid-1',
      'message_id': 'm-1',
      'peer': 'peer-1',
      'device_id': 'dev-peer',
      'ciphertext': Uint8List.fromList([1, 2, 3]),
      'created_at': now.millisecondsSinceEpoch,
      'silent': 0,
    });

    final entry = (await repo.outbox()).single;
    await repo.finishOutbox(entry, MessageStatus.sent);

    expect(await repo.outbox(), isEmpty);
    expect((await repo.message('m-1'))!.status, MessageStatus.read);
  });

  test('markRead marks messages read locally when /v1/keys/claim fails offline',
      () async {
    final keys = DeviceKeyStore(kv, 'u1');
    final mat = await keys.pendingOrGenerate();
    await keys.activate(mat);
    final store = await SignalStore.open(db.db, 'dev-u1', keys);

    // API client that always throws a network error on /v1/keys/claim.
    final api = ApiClient(
      baseUrl: 'https://api.example.test',
      httpClient: MockClient((_) async => throw const SocketException('offline')),
      onTokens: (_) async {},
    )..restore(SessionTokens(
        accessToken: 'tok',
        accessExpiresAt: DateTime.now().add(const Duration(hours: 1)),
        refreshToken: 'ref',
        refreshExpiresAt: DateTime.now().add(const Duration(days: 30)),
        userId: 'u1',
        deviceId: 'dev-u1',
      ));

    await repo.upsertContact({
      'user_id': 'peer-1',
      'display_name': 'Peer',
      'devices': [
        {
          'device_id': 'dev-peer',
          'identity_key': base64Encode(List.filled(33, 5)),
        }
      ],
    });
    final now = DateTime.now();
    for (var i = 0; i < 3; i++) {
      await addMessage(repo,
          peer: 'peer-1',
          id: 'offline-in-$i',
          sentAt: now.add(Duration(seconds: i)));
    }

    final messenger = Messenger(
      api: api,
      repo: repo,
      store: store,
      userId: 'u1',
      deviceId: 'dev-u1',
    );
    addTearDown(messenger.dispose);

    // Must not throw despite offline /v1/keys/claim failure.
    await messenger.markRead('peer-1');

    expect(await repo.unreadIncomingIds('direct:peer-1'), isEmpty);
    expect(await repo.outbox(), isEmpty);
    for (var i = 0; i < 3; i++) {
      expect((await repo.message('offline-in-$i'))!.readAt, isNotNull);
    }
  });
}
