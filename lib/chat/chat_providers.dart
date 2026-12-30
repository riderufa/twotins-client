import 'dart:async';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../auth/auth_controller.dart';
import '../crypto/prekey_maintainer.dart';
import '../crypto/signal_store.dart';
import '../providers.dart';
import '../storage/app_db.dart';
import 'chat_repository.dart';
import 'events.dart';
import 'lifecycle.dart';
import 'messenger.dart';
import 'push.dart';

export '../providers.dart' show dbDirectoryProvider;

/// How the account database is opened. Tests: plain SQLite in memory.
final dbOpenerProvider = Provider<DbOpener>((ref) => openSqlCipher);

final socketConnectorProvider = Provider<SocketConnector>((ref) => ioSocket);

/// Whether to keep the WebSocket open (off in unit tests).
final liveEventsProvider = Provider<bool>((ref) => true);

/// Prekey thresholds and periods (overridden in end-to-end tests).
final prekeyPolicyProvider = Provider<PrekeyPolicy>((ref) => const PrekeyPolicy());

/// Periodic timer factory for [ForegroundSync] (overridden in tests).
final periodicTimerProvider =
    Provider<PeriodicTimerFactory>((ref) => Timer.periodic);

/// One-shot timer factory for [EventChannel] reconnect backoff (overridden in tests).
final reconnectTimerProvider =
    Provider<OneShotTimerFactory>((ref) => Timer.new);

/// Optional observer called with each background sync or dispose future
/// started by [messengerProvider] (for deterministic tests).
final syncObserverProvider =
    Provider<void Function(String kind, Future<void> work)?>((ref) => null);

/// The messenger of the signed-in, device-bound account; null otherwise.
/// Opens the account database, starts the event channel and catches up
/// (contacts, inbox, outbox). Follows the app lifecycle ([ForegroundSync]:
/// catch up when the app is back on screen, prekey timer while it stays
/// there). Disposed on sign-out.
final messengerProvider = FutureProvider<Messenger?>((ref) async {
  final account = ref.watch(authProvider.select((s) =>
      s.stage == AuthStage.ready ? (s.userId!, s.deviceId!) : null));
  if (account == null) return null;
  final (userId, deviceId) = account;

  final dbDir = ref.read(dbDirectoryProvider);
  final messengerShutdown = ref.read(messengerShutdownProvider);
  final initDone = Completer<void>();
  var disposed = false;
  AppDb? openedDb;
  ChatRepository? openedRepo;
  Messenger? openedMessenger;
  PrekeyMaintainer? openedPrekeys;
  PushManager? openedPush;
  EventChannel? openedEvents;
  ForegroundSync? openedForeground;
  Future<void>? shutdownFuture;

  Future<void> shutdown() {
    return shutdownFuture ??= () async {
      // Wait for initialization to finish (or fail) before closing resources so
      // an in-progress open never races with account deletion wiping files.
      await initDone.future;
      openedForeground?.dispose();
      await openedEvents?.stop();
      await openedPush?.stop();
      openedMessenger?.dispose();
      // A key run in progress finishes its step before the database closes.
      await openedPrekeys?.dispose();
      await openedRepo?.dispose();
      await openedDb?.close();
    }();
  }

  messengerShutdown.register(shutdown);

  final onSync = ref.read(syncObserverProvider);
  final signOutHook = ref.read(signOutHookProvider);
  Future<void> Function()? unregisterPush;

  ref.onDispose(() {
    disposed = true;
    openedForeground?.dispose();
    if (unregisterPush != null) signOutHook.clear(unregisterPush);
    messengerShutdown.clear(shutdown);
    final work = shutdown();
    messengerShutdown.trackClosing(userId, work);
    onSync?.call('dispose', work);
    unawaited(work);
  });

  try {
    // Wait for any previous messenger of this same account to close its
    // database before reopening it (e.g. A -> sign out -> immediately A).
    await messengerShutdown.waitForClose(userId);
    if (disposed) {
      initDone.complete();
      return null;
    }

    final db = openedDb = await AppDb.open(
      userId: userId,
      secrets: ref.read(keyValueStoreProvider),
      opener: ref.read(dbOpenerProvider),
      directory: dbDir,
    );
    if (disposed) {
      initDone.complete();
      return null;
    }
    final attachmentStorage = await AttachmentStorage.open(
      userId: userId,
      baseDirectory: dbDir,
      cacheDirectory: dbDir == null ? null : '$dbDir/cache',
    );
    if (disposed) {
      initDone.complete();
      return null;
    }
    final keyStore = ref.read(deviceKeyStoreProvider(userId));
    final store = await SignalStore.open(db.db, deviceId, keyStore);
    if (disposed) {
      initDone.complete();
      return null;
    }
    final repo = openedRepo = ChatRepository(db.db);
    final auth = ref.read(authProvider.notifier);
    final rootApi = ref.read(apiClientProvider);
    final accountApi = rootApi.forAccount(userId);
    Future<void> onAccountSessionLost() {
      if (disposed) return Future<void>.value();
      return auth.onSessionLost(expectedUserId: userId);
    }
    final settings = ref.read(settingsStoreProvider);
    final readReceipts = await settings.readReceiptsEnabled(userId);
    if (disposed) {
      initDone.complete();
      return null;
    }
    final policy = ref.read(prekeyPolicyProvider);
    final prekeys = openedPrekeys = PrekeyMaintainer(
      api: accountApi,
      store: store,
      keys: keyStore,
      policy: policy,
      onSessionLost: onAccountSessionLost,
    );
    final messenger = openedMessenger = Messenger(
      api: accountApi,
      repo: repo,
      store: store,
      userId: userId,
      deviceId: deviceId,
      readReceiptsEnabled: readReceipts,
      onReadReceiptsChanged: (v) => settings.setReadReceiptsEnabled(userId, v),
      onSessionLost: onAccountSessionLost,
      prekeys: prekeys,
      attachmentStorage: attachmentStorage,
    );
    unawaited(messenger.startupAttachmentMaintenance().catchError((Object _) {}));

    final pushGateway = ref.read(pushGatewayProvider);
    final isIosPush = pushGateway is PlatformPushGateway;
    final push = openedPush = PushManager(
      api: accountApi,
      gateway: pushGateway,
      onInboxSignal: () async {
        if (disposed) return;
        try {
          await messenger.fetchInbox();
        } on Object {
          // Offline or transient error.
        }
      },
      onSessionLost: onAccountSessionLost,
      wasPermissionAsked: isIosPush
          ? settings.iosPushPermissionAsked
          : settings.pushPermissionAsked,
      markPermissionAsked: isIosPush
          ? settings.markIosPushPermissionAsked
          : settings.markPushPermissionAsked,
    );
    unregisterPush = push.unregister;
    signOutHook.register(unregisterPush);

    // On start and on every (re)connect: also replenish / rotate prekeys, in
    // the background (a pending batch from an earlier run is published first).
    Future<void> catchUp() {
      if (disposed) return Future<void>.value();
      final work = () async {
        if (disposed) return;
        final pushReg = push.ensureRegistered().catchError((Object _) {});
        final keyRefresh = prekeys.refresh().catchError((Object _) {});
        final previewClear =
            messenger.clearExpiredPreviewCache().catchError((Object _) {});
        try {
          if (!disposed) await messenger.syncBlocks();
        } on Object {
          // Offline or transient error.
        }
        try {
          if (!disposed) await messenger.syncContacts();
        } on Object {
          // Offline or transient error.
        }
        try {
          if (!disposed) await messenger.syncGroups();
          if (!disposed) await messenger.syncGroupInvites();
        } on Object {
          // Offline or transient error.
        }
        try {
          if (!disposed) await messenger.seedReviewSamples();
        } on Object {
          // Offline or transient error; retried on the next sync.
        }
        try {
          if (!disposed) await messenger.fetchInbox();
          if (!disposed) await messenger.flushOutbox();
          // Contacts were re-read: messages held for lack of a device are queued
          // again (and sent). Nothing newer is queued while they are held.
          if (!disposed) await messenger.retryHeld();
        } on Object {
          // Offline or a transient error: the next signal or reconnect retries.
        }
        await Future.wait([pushReg, keyRefresh, previewClear]);
      }();
      onSync?.call('catchUp', work);
      return work;
    }

    unawaited(push.start());

    EventChannel? events;
    if (ref.read(liveEventsProvider)) {
      events = openedEvents = EventChannel(
        api: accountApi,
        connect: ref.read(socketConnectorProvider),
        createTimer: ref.read(reconnectTimerProvider),
        onConnected: catchUp,
        onSessionRevoked: onAccountSessionLost,
        onEvent: (type, data) async {
          if (disposed) return;
          switch (type) {
            case 'inbox':
              await messenger.fetchInbox();
            case 'contact_added':
              await messenger.syncContacts();
            case 'identity_changed':
              final user = data['user_id'] as String?;
              if (user != null) await messenger.refreshContact(user);
            case 'group_invite':
              await messenger.syncGroupInvites();
            case 'group_invite_response':
              await messenger.syncGroups();
          }
        },
      )..start();
    } else {
      unawaited(catchUp());
    }

    // Back on screen: the socket may sit in its reconnect back-off and pushes
    // do not arrive everywhere, so fetch and send now and reconnect at once.
    final foreground = openedForeground = ForegroundSync(
      initial: ref.read(appLifecycleProvider),
      keyCheckEvery: policy.checkEvery,
      createTimer: ref.read(periodicTimerProvider),
      onKeyTimer: () {
        if (disposed) return;
        final work = prekeys.refresh();
        onSync?.call('keyTimer', work);
        unawaited(work);
      },
      onResumed: () {
        if (disposed) return;
        // A new connection runs catchUp, which covers the rest.
        if (events?.reconnectNow() ?? false) return;
        final work = Future.wait<void>([
          push.ensureRegistered().catchError((Object _) {}),
          prekeys.refresh().catchError((Object _) {}),
          messenger.clearExpiredPreviewCache().catchError((Object _) {}),
          messenger.fetchInbox().then<void>((_) {}, onError: (_) {}),
          messenger.flushOutbox().catchError((Object _) {}),
          messenger.retryHeld().catchError((Object _) {}),
        ]);
        onSync?.call('resumed', work);
        unawaited(work);
      },
    );
    // Closed by Riverpod when this provider is disposed (sign-out).
    ref.listen(appLifecycleProvider, (_, next) => foreground.onLifecycle(next));

    initDone.complete();
    return messenger;
  } on Object {
    if (!initDone.isCompleted) initDone.complete();
    rethrow;
  }
}, retry: (_, _) => null);

/// [load]s now, then after each batch of changes [apply] turns the current
/// value into the next one (or returns it unchanged to skip). Changes are
/// listened to before the first load, and changes that arrive while a query
/// runs are merged into one batch, so nothing is missed and bursts cost one
/// query. If a full [load] fails, the error is passed on and the next change
/// loads again from scratch (changes from before it are dropped: the new
/// load reads them anyway), so the buffer never grows while nothing is
/// loaded. Cancelling the stream (the provider is disposed) stops listening
/// at once, also while idle; the stream closes when [changes] does.
Stream<T> watchChanges<T>(
  Stream<ChatChanges> changes,
  Future<T> Function() load,
  Future<T> Function(T current, ChatChanges batch) apply,
) {
  late final StreamController<T> out;
  StreamSubscription<ChatChanges>? sub;
  final pending = <ChatChanges>[];
  var cancelled = false;
  var loaded = false;
  var loading = false;
  var running = false;
  late T current;

  void fail(Object e, StackTrace st) {
    if (!cancelled && !out.isClosed) out.addError(e, st);
  }

  Future<void> drain() async {
    if (running || !loaded) return;
    running = true;
    try {
      while (!cancelled && pending.isNotEmpty) {
        final batch = ChatChanges.merge(pending);
        pending.clear();
        final next = await apply(current, batch);
        if (cancelled || out.isClosed) return;
        if (!identical(next, current)) {
          current = next;
          out.add(next);
        }
      }
    } on Object catch (e, st) {
      fail(e, st);
    } finally {
      running = false;
    }
  }

  void startLoad() {
    loading = true;
    load().then((v) {
      loading = false;
      if (cancelled || out.isClosed) return;
      current = v;
      loaded = true;
      out.add(v);
      unawaited(drain());
    }, onError: (Object e, StackTrace st) {
      loading = false;
      // Changes seen so far are covered by the next full load.
      pending.clear();
      fail(e, st);
    });
  }

  out = StreamController<T>(
    onListen: () {
      sub = changes.listen((c) {
        if (!loaded && !loading) {
          // The first load failed: load again instead of buffering.
          if (!cancelled) startLoad();
          return;
        }
        pending.add(c);
        unawaited(drain());
      }, onDone: () {
        if (!cancelled && !out.isClosed) unawaited(out.close());
      });
      startLoad();
    },
    onCancel: () async {
      cancelled = true;
      await sub?.cancel();
    },
  );
  return out.stream;
}

/// The chat list. A new or removed chat reloads the list (one query); a
/// change in some chats reloads only those rows and re-sorts.
final chatsProvider = StreamProvider<List<ChatSummary>>((ref) async* {
  final m = await ref.watch(messengerProvider.future);
  if (m == null) return;
  final repo = m.repo;
  yield* watchChanges<List<ChatSummary>>(repo.changes, repo.chats,
      (list, c) async {
    if (c.list) return repo.chats();
    if (c.conversations.isEmpty) return list;
    final fresh = {for (final s in await repo.chatsByIds(c.conversations)) s.id: s};
    return [
      for (final s in list)
        if (!c.conversations.contains(s.id)) s else ?fresh[s.id],
      for (final s in fresh.values)
        if (!list.any((o) => o.id == s.id)) s,
    ]..sort(ChatSummary.compare);
  });
});

/// One chat's header data: conversation (unread count), contact (name, key
/// state) and latest message. Reloads only when this conversation changed.
/// Disposed when no screen shows the chat.
final conversationProvider =
    StreamProvider.autoDispose.family<ChatSummary?, String>((ref, id) async* {
  final m = await ref.watch(messengerProvider.future);
  if (m == null) return;
  final repo = m.repo;
  yield* watchChanges<ChatSummary?>(repo.changes, () => repo.chat(id),
      (cur, c) async => c.conversations.contains(id) ? repo.chat(id) : cur);
});

/// Message history of a conversation, newest first, loaded in pages
/// ([loadMore] for older messages). New and updated messages of this
/// conversation are re-read by id and merged in place; nothing else reloads.
class MessageHistory extends AsyncNotifier<List<ChatMessage>> {
  MessageHistory(this.conversationId);
  final String conversationId;

  static const pageSize = 50;

  ChatRepository? _repo;
  bool _hasMore = false;
  bool _loadingMore = false;

  /// Incremented by every [build]: queued work of an older build is dropped.
  int _generation = 0;

  /// Serializes page loads and merges, so they never interleave.
  Future<void> _tail = Future.value();

  /// Whether older messages may exist beyond the loaded ones.
  bool get hasMore => _hasMore;

  @override
  Future<List<ChatMessage>> build() async {
    _generation++;
    _tail = Future.value();
    _hasMore = false;
    _loadingMore = false;
    final m = await ref.watch(messengerProvider.future);
    if (m == null) {
      _repo = null;
      return const [];
    }
    final repo = _repo = m.repo;
    // Listen before the first page is read: a change in between is merged
    // after it.
    final sub = repo.changes.listen((c) {
      final ids = c.messages[conversationId];
      if (ids != null) _enqueue((run) async => run ? _merge(repo, ids) : null);
    });
    ref.onDispose(sub.cancel);
    final page = await repo.messages(conversationId, limit: pageSize);
    _hasMore = page.length == pageSize;
    return page;
  }

  /// Runs [f] after the queued work, once the first page is there. [f] gets
  /// false instead when it must not touch the state: the first page failed
  /// or a newer [build] started (its own listener and pages take over).
  void _enqueue(Future<void> Function(bool run) f) {
    final generation = _generation;
    _tail = _tail.then((_) async {
      var run = generation == _generation;
      if (run) {
        try {
          await future;
        } on Object {
          run = false;
        }
      }
      await f(run && generation == _generation);
    }).catchError((Object _) {});
  }

  /// Loads the next page of older messages. Completes when it is merged; a
  /// call while one is loading or with nothing more to load does nothing.
  Future<void> loadMore() {
    final repo = _repo;
    if (repo == null || !_hasMore || _loadingMore) return Future.value();
    _loadingMore = true;
    final done = Completer<void>();
    _enqueue((run) async {
      try {
        if (!run) return;
        final list = state.value ?? const <ChatMessage>[];
        final oldest = list.lastOrNull?.seq;
        final page = await repo.messages(conversationId,
            beforeSeq: oldest, limit: pageSize);
        _hasMore = page.length == pageSize;
        final known = {for (final x in list) x.id};
        state = AsyncData([
          ...list,
          for (final x in page)
            if (!known.contains(x.id)) x,
        ]);
      } finally {
        // A newer build has reset the flag itself.
        if (run) _loadingMore = false;
        done.complete();
      }
    });
    return done.future;
  }

  Future<void> _merge(ChatRepository repo, Set<String> ids) async {
    final fresh = await repo.messagesByIds(conversationId, ids);
    if (fresh.isEmpty) return;
    final list = state.value ?? const <ChatMessage>[];
    // Older than everything loaded while more pages exist: it shows up when
    // that page is loaded.
    final oldest = _hasMore ? list.lastOrNull?.seq : null;
    final byId = {for (final x in list) x.id: x};
    for (final x in fresh) {
      if (byId.containsKey(x.id) || oldest == null || x.seq! > oldest) {
        byId[x.id] = x;
      }
    }
    state = AsyncData(byId.values.toList()
      ..sort((a, b) => b.seq!.compareTo(a.seq!)));
  }
}

/// Newest first; see [MessageHistory]. Disposed (pages and listener freed)
/// when no screen shows the chat.
final messagesProvider = AsyncNotifierProvider.autoDispose
    .family<MessageHistory, List<ChatMessage>, String>(MessageHistory.new);

final readReceiptsProvider = StreamProvider<bool>((ref) async* {
  final m = await ref.watch(messengerProvider.future);
  if (m == null) return;
  yield* watchChanges<bool>(m.repo.changes, () async => m.readReceiptsEnabled,
      (cur, c) async => c.settings ? m.readReceiptsEnabled : cur);
});

/// Whether OS notifications are currently enabled for the app.
/// Refreshes whenever the app resumes (e.g. returning from system settings).
final notificationsEnabledProvider = FutureProvider.autoDispose<bool>((ref) {
  ref.watch(appLifecycleProvider.select((s) => s == AppLifecycleState.resumed));
  return ref.watch(pushGatewayProvider).areNotificationsEnabled();
});

final groupInvitesProvider = StreamProvider<List<GroupInviteInfo>>((ref) async* {
  final m = await ref.watch(messengerProvider.future);
  if (m == null) return;
  yield* watchChanges<List<GroupInviteInfo>>(
    m.repo.changes,
    m.repo.pendingGroupInvites,
    (cur, c) async => c.invites ? m.repo.pendingGroupInvites() : cur,
  );
});

final groupMembersProvider = StreamProvider.autoDispose
    .family<List<GroupMember>, String>((ref, groupId) async* {
  final m = await ref.watch(messengerProvider.future);
  if (m == null) return;
  final convId = Conversation.groupConversationId(groupId);
  yield* watchChanges<List<GroupMember>>(
    m.repo.changes,
    () => m.repo.groupMembers(groupId),
    (cur, c) async => c.conversations.contains(convId)
        ? m.repo.groupMembers(groupId)
        : cur,
  );
});

final blockedUsersProvider = StreamProvider<List<BlockedUser>>((ref) async* {
  final m = await ref.watch(messengerProvider.future);
  if (m == null) return;
  yield* watchChanges<List<BlockedUser>>(
    m.repo.changes,
    m.repo.blockedUsers,
    (cur, c) async => c.blocks ? m.repo.blockedUsers() : cur,
  );
});

final blockedUserIdsProvider = Provider<Set<String>>((ref) {
  final list = ref.watch(blockedUsersProvider).value ?? const <BlockedUser>[];
  return {for (final b in list) b.userId};
});
