import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger/chat/chat_providers.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/storage/app_db.dart';
import 'package:messenger/storage/secure_store.dart';

import 'support/messages.dart';
import 'support/test_db.dart';

/// Counts list queries, to tell a full reload from a targeted one.
class _CountingRepo extends ChatRepository {
  _CountingRepo(super.db);
  int fullLoads = 0;
  final byIds = <List<String>>[];

  @override
  Future<List<ChatSummary>> chats() {
    fullLoads++;
    return super.chats();
  }

  @override
  Future<List<ChatSummary>> chatsByIds(Iterable<String> ids) {
    byIds.add(ids.toList()..sort());
    return super.chatsByIds(ids);
  }
}

class _FakeMessenger implements Messenger {
  _FakeMessenger(this.repo);
  @override
  final ChatRepository repo;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, dynamic> _contactJson(String id, String name) => {
      'user_id': id,
      'display_name': name,
      'devices': [
        {'device_id': 'dev-$id', 'identity_key': base64Encode([1, 2, 3])}
      ],
    };

/// Waits for a provider to satisfy [check] using its listener rather than
/// polling on a wall-clock timer.
Future<void> _waitForProvider<T>(
  ProviderContainer c,
  ProviderListenable<T> provider,
  bool Function(T value) check,
) async {
  final cur = c.read(provider);
  if (check(cur)) return;
  final done = Completer<void>();
  final sub = c.listen(provider, (_, next) {
    if (!done.isCompleted && check(next)) done.complete();
  });
  try {
    await done.future.timeout(const Duration(seconds: 10));
  } finally {
    sub.close();
  }
}

/// Waits for the next item on [controller] / event callback without polling.
Future<void> _waitForSignal(
  Stream<void> signal,
  bool Function() check,
) async {
  if (check()) return;
  final done = Completer<void>();
  final sub = signal.listen((_) {
    if (!done.isCompleted && check()) done.complete();
  });
  try {
    await done.future.timeout(const Duration(seconds: 10));
  } finally {
    await sub.cancel();
  }
}

void main() {
  late Directory tmp;
  late AppDb db;
  late _CountingRepo repo;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('chat_repository_test');
    db = await AppDb.open(
        userId: 'me', secrets: MemoryStore(), opener: ffiOpener, directory: tmp.path);
    repo = _CountingRepo(db.db);
  });

  tearDown(() async {
    await repo.dispose();
    await db.close();
    await tmp.delete(recursive: true);
  });

  group('history', () {
    test('sorted by local order, not by the sender clock', () async {
      final now = DateTime.now();
      // The second message claims to be an hour older (a wrong clock).
      await addMessage(repo, peer: 'bob', id: 'first', sentAt: now);
      await addMessage(repo,
          peer: 'bob',
          id: 'second',
          sentAt: now.subtract(const Duration(hours: 1)));
      await addMessage(repo, peer: 'bob', id: 'third', outgoing: true, sentAt: now);
      final page = await repo.messages('direct:bob');
      expect(page.map((m) => m.id), ['third', 'second', 'first']);
      expect(page[0].seq! > page[1].seq! && page[1].seq! > page[2].seq!, isTrue);
    });

    test('pages by a seq cursor without gaps or overlaps', () async {
      await repo.write((w) async {
        await repo.ensureDirect(w, 'bob');
        for (var i = 0; i < 120; i++) {
          await repo.insertIncoming(
              w,
              ChatMessage(
                id: 'm$i',
                conversationId: 'direct:bob',
                senderUserId: 'bob',
                outgoing: false,
                body: 'm$i',
                sentAt: DateTime.now(),
                status: MessageStatus.received,
              ));
        }
      });
      // Another conversation's messages never show up.
      await addMessage(repo, peer: 'alice', id: 'other');
      final seen = <String>[];
      int? cursor;
      final sizes = <int>[];
      while (true) {
        final page = await repo.messages('direct:bob', beforeSeq: cursor, limit: 50);
        if (page.isEmpty) break;
        sizes.add(page.length);
        seen.addAll(page.map((m) => m.id));
        cursor = page.last.seq;
      }
      expect(sizes, [50, 50, 20]);
      expect(seen, [for (var i = 119; i >= 0; i--) 'm$i']);
    });

    test('a held message sent again keeps its place', () async {
      final held = await addMessage(repo,
          peer: 'bob', id: 'held', outgoing: true, status: MessageStatus.blocked);
      await addMessage(repo, peer: 'bob', id: 'later');
      await repo.storeOutgoing(held.withStatus(MessageStatus.pending));
      final page = await repo.messages('direct:bob');
      expect(page.map((m) => m.id), ['later', 'held']);
      expect(page[1].seq, held.seq);
      expect(page[1].status, MessageStatus.pending);
      // The latest message of the chat is still the later one.
      final conv = (await db.db.query('conversations',
              where: 'id = ?', whereArgs: ['direct:bob']))
          .single;
      expect(conv['last_message_id'], 'later');
    });
  });

  group('chat list', () {
    test('one query: contacts with their latest message and unread count, '
        'newest first, chats without messages last by name', () async {
      await repo.upsertContact(_contactJson('bob', 'Bob'));
      await repo.upsertContact(_contactJson('alice', 'Alice'));
      await repo.upsertContact(_contactJson('zoe', 'Zoe'));
      await repo.upsertContact(_contactJson('dan', 'Dan'));
      await addMessage(repo, peer: 'bob', id: 'b1');
      await addMessage(repo, peer: 'alice', id: 'a1');
      await addMessage(repo, peer: 'bob', id: 'b2', outgoing: true);
      await addMessage(repo, peer: 'bob', id: 'b3');
      // Not a contact: not listed.
      await addMessage(repo, peer: 'stranger', id: 's1');

      final chats = await repo.chats();
      expect(chats.map((c) => c.title), ['Bob', 'Alice', 'Dan', 'Zoe']);
      expect(chats[0].last!.id, 'b3');
      expect(chats[0].conversation.unreadCount, 2);
      expect(chats[1].conversation.unreadCount, 1);
      expect(chats[2].last, isNull);

      await repo.markIncomingRead('direct:bob', ['b1', 'b3'], DateTime.now());
      expect((await repo.chat('direct:bob'))!.conversation.unreadCount, 0);
      expect(await repo.chat('direct:stranger'), isNull);
    });

    test('provider: a message reloads only its chat; a new contact reloads '
        'the list', () async {
      await repo.upsertContact(_contactJson('bob', 'Bob'));
      await repo.upsertContact(_contactJson('alice', 'Alice'));
      final c = ProviderContainer(overrides: [
        messengerProvider.overrideWith((ref) async => _FakeMessenger(repo)),
      ]);
      addTearDown(c.dispose);
      final sub = c.listen(chatsProvider, (_, _) {});
      addTearDown(sub.close);
      await _waitForProvider(c, chatsProvider, (v) => v.value != null);
      expect(repo.fullLoads, 1);

      // Without messages Bob is listed after Alice by name; a message to Bob
      // moves him up.
      expect(c.read(chatsProvider).value!.map((s) => s.title), ['Alice', 'Bob']);
      await addMessage(repo, peer: 'bob', id: 'b1');
      await _waitForProvider(
          c, chatsProvider, (v) => v.value?.first.title == 'Bob');
      expect(repo.fullLoads, 1);
      expect(repo.byIds.last, ['direct:bob']);
      expect(c.read(chatsProvider).value!.first.conversation.unreadCount, 1);

      await repo.upsertContact(_contactJson('carol', 'Carol'));
      await _waitForProvider(
          c, chatsProvider, (v) => v.value?.length == 3);
      expect(repo.fullLoads, 2);
    });
  });

  group('changes', () {
    late List<ChatChanges> events;
    late StreamSubscription<ChatChanges> sub;

    setUp(() {
      events = [];
      sub = repo.changes.listen(events.add);
    });
    tearDown(() => sub.cancel());

    Future<void> flushEvents() => Future<void>.delayed(Duration.zero);

    test('name the conversation and the message that changed', () async {
      await repo.upsertContact(_contactJson('bob', 'Bob'));
      await flushEvents();
      expect(events.single.list, isTrue); // a new chat
      expect(events.single.conversations, {'direct:bob'});

      events.clear();
      await repo.upsertContact(_contactJson('bob', 'Bobby'));
      await flushEvents();
      expect(events.single.list, isFalse);
      expect(events.single.conversations, {'direct:bob'});

      events.clear();
      final m = await addMessage(repo, peer: 'bob', id: 'm1', outgoing: true,
          status: MessageStatus.pending);
      await addMessage(repo, peer: 'bob', id: 'm2');
      await flushEvents();
      expect(events.map((e) => e.messages), [
        {'direct:bob': {'m1'}},
        {'direct:bob': {'m2'}},
      ]);
      expect(events.every((e) => e.conversations.contains('direct:bob')), isTrue);

      // A status change of a message that is not the latest one: only the
      // message; the chat list row (which shows the latest one) stays.
      events.clear();
      await repo.finishOutbox(
          OutboxEntry('c', m.id, 'bob', 'dev-bob', utf8.encode('x')),
          MessageStatus.sent);
      await flushEvents();
      expect(events.single.messages, {'direct:bob': {'m1'}});
      expect(events.single.conversations, isEmpty);

      // Marking read changes the unread count.
      events.clear();
      await repo.markIncomingRead('direct:bob', ['m2'], DateTime.now());
      await flushEvents();
      expect(events.single.conversations, {'direct:bob'});
      expect(events.single.messages, {'direct:bob': {'m2'}});

      // Marking read again changes nothing and says so.
      events.clear();
      await repo.markIncomingRead('direct:bob', ['m2'], DateTime.now());
      await flushEvents();
      expect(events, isEmpty);

      // The latest message changes status (sent, then read by Bob): the chat
      // list row is told too.
      final last = await addMessage(repo, peer: 'bob', id: 'm3', outgoing: true,
          status: MessageStatus.pending);
      events.clear();
      await repo.finishOutbox(
          OutboxEntry('c3', last.id, 'bob', 'dev-bob', utf8.encode('x')),
          MessageStatus.sent);
      await repo.write(
          (w) => repo.markOutgoingRead(w, 'direct:bob', ['m3'], DateTime.now()));
      await flushEvents();
      expect(events, hasLength(2));
      for (final e in events) {
        expect(e.conversations, {'direct:bob'});
        expect(e.messages, {'direct:bob': {'m3'}});
      }
      expect((await repo.chat('direct:bob'))!.last!.status, MessageStatus.read);
    });

    test('key mismatch and confirmation reach the chat header', () async {
      await repo.upsertContact(_contactJson('bob', 'Bob'));
      final c = ProviderContainer(overrides: [
        messengerProvider.overrideWith((ref) async => _FakeMessenger(repo)),
      ]);
      addTearDown(c.dispose);
      final sub = c.listen(conversationProvider('direct:bob'), (_, _) {});
      addTearDown(sub.close);
      await _waitForProvider(c, conversationProvider('direct:bob'),
          (v) => v.value?.contact?.keyChanged == false);

      await repo.write((w) => repo.markKeyMismatch(
          w, 'bob', 'dev-bob', Uint8List.fromList([9, 9, 9])));
      await _waitForProvider(c, conversationProvider('direct:bob'),
          (v) => v.value?.contact?.keyChanged == true);
      await repo.confirmKey('bob', seen: (await repo.contact('bob'))!);
      await _waitForProvider(c, conversationProvider('direct:bob'),
          (v) => v.value?.contact?.keyChanged == false);
    });

    test('a rolled-back write publishes nothing', () async {
      await repo.upsertContact(_contactJson('bob', 'Bob'));
      await flushEvents();
      events.clear();
      await expectLater(
          repo.write((w) async {
            await repo.saveOutgoing(
                w,
                ChatMessage(
                  id: 'lost',
                  conversationId: 'direct:bob',
                  outgoing: true,
                  body: 'x',
                  sentAt: DateTime.now(),
                  status: MessageStatus.pending,
                ));
            throw StateError('abort');
          }),
          throwsStateError);
      await flushEvents();
      expect(events, isEmpty);
      expect(await repo.message('lost'), isNull);
    });
  });

  group('unread and preview', () {
    test('undecryptable and unsupported incoming messages count as unread',
        () async {
      await repo.upsertContact(_contactJson('bob', 'Bob'));
      await addMessage(repo, peer: 'bob', id: 'ok');
      await addMessage(repo,
          peer: 'bob', id: 'bad', status: MessageStatus.undecryptable);
      await addMessage(repo,
          peer: 'bob', id: 'new', status: MessageStatus.unsupported);
      await addMessage(repo, peer: 'bob', id: 'mine', outgoing: true);
      expect((await repo.chat('direct:bob'))!.conversation.unreadCount, 3);
      expect(await repo.unreadIncomingIds('direct:bob'), ['ok', 'bad', 'new']);
      // A read receipt names only messages the sender knows.
      expect(await repo.unreadIncomingIds('direct:bob', receiptable: true),
          ['ok', 'new']);
      await repo.markIncomingRead(
          'direct:bob', ['ok', 'bad', 'new'], DateTime.now());
      expect((await repo.chat('direct:bob'))!.conversation.unreadCount, 0);
    });

    test('a status change of the latest message by saveOutgoing marks its '
        'conversation changed (chat list preview)', () async {
      await repo.upsertContact(_contactJson('bob', 'Bob'));
      final m = await addMessage(repo,
          peer: 'bob',
          id: 'out',
          outgoing: true,
          status: MessageStatus.unreachable);
      final events = <ChatChanges>[];
      final sub = repo.changes.listen(events.add);
      addTearDown(sub.cancel);
      await repo.storeOutgoing(m.withStatus(MessageStatus.pending));
      await Future<void>.delayed(Duration.zero);
      expect(events.single.conversations, contains('direct:bob'));
      expect((await repo.chat('direct:bob'))!.last!.status,
          MessageStatus.pending);
    });
  });

  group('watchChanges', () {
    test('cancelled while idle: stops listening at once', () async {
      final source = StreamController<ChatChanges>.broadcast();
      addTearDown(source.close);
      final updates = StreamController<void>.broadcast();
      addTearDown(updates.close);
      var applies = 0;
      final values = <int>[];
      final sub = watchChanges<int>(source.stream, () async => 0,
          (cur, _) async => cur + ++applies).listen((v) {
        values.add(v);
        updates.add(null);
      });
      await _waitForSignal(updates.stream, () => values.isNotEmpty);
      source.add(ChatChanges()..settings = true);
      await _waitForSignal(updates.stream, () => values.length == 2);
      expect(source.hasListener, isTrue);

      await sub.cancel(); // idle: no query running
      expect(source.hasListener, isFalse);
      source.add(ChatChanges()..settings = true);
      await Future<void>.delayed(Duration.zero);
      expect(applies, 1);
    });

    test('changes during a query are merged into one more query', () async {
      final source = StreamController<ChatChanges>.broadcast();
      addTearDown(source.close);
      final updates = StreamController<void>.broadcast();
      addTearDown(updates.close);
      final firstBatchStarted = Completer<void>();
      final gate = Completer<void>();
      final batches = <ChatChanges>[];
      final values = <int>[];
      final sub = watchChanges<int>(source.stream, () async => 0,
          (cur, batch) async {
        batches.add(batch);
        if (batches.length == 1) {
          firstBatchStarted.complete();
          await gate.future;
        }
        return cur + 1;
      }).listen((v) {
        values.add(v);
        updates.add(null);
      });
      addTearDown(sub.cancel);
      await _waitForSignal(updates.stream, () => values.isNotEmpty);
      source.add(ChatChanges()..conversation('a'));
      await firstBatchStarted.future.timeout(const Duration(seconds: 10));
      source.add(ChatChanges()..conversation('b'));
      source.add(ChatChanges()..conversation('c'));
      // Flush microtasks so both events are delivered before releasing gate.
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await _waitForSignal(updates.stream, () => values.length == 3);
      expect(batches, hasLength(2));
      expect(batches[1].conversations, {'b', 'c'});
    });

    test('a failed first load is retried on the next change; changes are not '
        'buffered meanwhile', () async {
      final source = StreamController<ChatChanges>.broadcast();
      addTearDown(source.close);
      final updates = StreamController<void>.broadcast();
      addTearDown(updates.close);
      var loads = 0;
      var applies = 0;
      final values = <int>[];
      final errors = <Object>[];
      final sub = watchChanges<int>(source.stream, () async {
        loads++;
        if (loads == 1) throw StateError('database busy');
        return 10;
      }, (cur, _) async {
        applies++;
        return cur + 1;
      }).listen((v) {
        values.add(v);
        updates.add(null);
      }, onError: (Object e) {
        errors.add(e);
        updates.add(null);
      });
      addTearDown(sub.cancel);
      await _waitForSignal(updates.stream, () => errors.isNotEmpty);
      expect(values, isEmpty);

      // The next change loads again from scratch (no apply for it: the load
      // reads it), and later changes apply as usual.
      source.add(ChatChanges()..conversation('a'));
      await _waitForSignal(updates.stream, () => values.isNotEmpty);
      expect(loads, 2);
      expect(values, [10]);
      expect(applies, 0);
      source.add(ChatChanges()..conversation('b'));
      await _waitForSignal(updates.stream, () => values.length == 2);
      expect(values, [10, 11]);
      expect(applies, 1);
    });

    test('a provider built on it recovers after a failed first load', () async {
      final source = StreamController<ChatChanges>.broadcast();
      addTearDown(source.close);
      var fail = true;
      final provider = StreamProvider<int>((ref) => watchChanges<int>(
          source.stream,
          () async => fail ? throw StateError('no') : 7,
          (cur, _) async => cur));
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final sub = c.listen(provider, (_, _) {});
      addTearDown(sub.close);
      await _waitForProvider(c, provider, (v) => v.hasError);
      fail = false;
      source.add(ChatChanges()..settings = true);
      await _waitForProvider(c, provider, (v) => v.value == 7);
    });

    test('closes when the source closes', () async {
      final source = StreamController<ChatChanges>.broadcast();
      final done = Completer<void>();
      watchChanges<int>(source.stream, () async => 0, (cur, _) async => cur)
          .listen(null, onDone: done.complete);
      await Future<void>.delayed(Duration.zero);
      await source.close();
      await done.future.timeout(const Duration(seconds: 2));
    });
  });

  group('MessageHistory', () {
    late ProviderContainer c;
    const conv = 'direct:bob';

    setUp(() async {
      await repo.write((w) async {
        await repo.ensureDirect(w, 'bob');
        for (var i = 0; i < 120; i++) {
          await repo.saveOutgoing(
              w,
              ChatMessage(
                id: 'm$i',
                conversationId: conv,
                outgoing: true,
                body: 'm$i',
                sentAt: DateTime.now(),
                status: MessageStatus.sent,
              ));
        }
      });
      c = ProviderContainer(overrides: [
        messengerProvider.overrideWith((ref) async => _FakeMessenger(repo)),
      ]);
    });
    tearDown(() => c.dispose());

    Future<List<String>> ids() async =>
        (await c.read(messagesProvider(conv).future)).map((m) => m.id).toList();

    test('loads pages of older messages on demand', () async {
      final sub = c.listen(messagesProvider(conv), (_, _) {});
      addTearDown(sub.close);
      final first = await ids();
      expect(first.length, MessageHistory.pageSize);
      expect(first.first, 'm119');
      final h = c.read(messagesProvider(conv).notifier);
      expect(h.hasMore, isTrue);

      await h.loadMore();
      expect((await ids()).length, 100);
      await h.loadMore();
      final all = await ids();
      expect(all, [for (var i = 119; i >= 0; i--) 'm$i']);
      expect(h.hasMore, isFalse);
      await h.loadMore(); // nothing more: no change
      expect((await ids()).length, 120);
    });

    test('merges new and changed messages of its chat only', () async {
      final sub = c.listen(messagesProvider(conv), (_, _) {});
      addTearDown(sub.close);
      await ids();

      // New message: on top, without reloading the page.
      await addMessage(repo, peer: 'bob', id: 'new');
      await _waitForProvider(
          c, messagesProvider(conv), (v) => v.value?.firstOrNull?.id == 'new');
      expect((await ids()).length, MessageHistory.pageSize + 1);

      // A loaded message changes status in place.
      await repo.finishOutbox(
          OutboxEntry('c1', 'm119', 'bob', 'dev-bob', utf8.encode('x')),
          MessageStatus.failed);
      await _waitForProvider(
          c,
          messagesProvider(conv),
          (v) =>
              v.value?.any((m) => m.id == 'm119' && m.status == MessageStatus.failed) ==
              true);

      // A change to a message beyond the loaded pages is not pulled in.
      await repo.finishOutbox(
          OutboxEntry('c2', 'm0', 'bob', 'dev-bob', utf8.encode('x')),
          MessageStatus.failed);
      // Another chat's message does not touch this one.
      await addMessage(repo, peer: 'alice', id: 'elsewhere');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final list = await ids();
      expect(list, isNot(contains('m0')));
      expect(list, isNot(contains('elsewhere')));

      // Loading the older pages then shows m0 with its new status.
      final h = c.read(messagesProvider(conv).notifier);
      await h.loadMore();
      await h.loadMore();
      final m0 = (await c.read(messagesProvider(conv).future)).last;
      expect(m0.id, 'm0');
      expect(m0.status, MessageStatus.failed);
    });
  });
}
