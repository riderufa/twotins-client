import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/l10n/strings_en.dart';
import 'package:messenger/main.dart';
import 'package:messenger/storage/install_guard.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:path/path.dart' as p;

void main() {
  group('reconcileInstall', () {
    test('iOS reinstall: missing file, populated keychain wipes keychain and creates paired marker',
        () async {
      final store = MemoryStore()
        ..data['auth.session'] = '{"access_token":"old"}'
        ..data['auth.device'] = '{"device_id":"d1"}'
        ..data['e2ee.keys.active'] = '{"registration_id":1}'
        ..data['e2ee.keys.pending'] = '{"registration_id":2}'
        ..data['db.key.u1'] = 'secret-db-key'
        ..data['pref.read_receipts.u1'] = '0'
        ..data['dev.passkeys'] = '[]'
        ..data[installIdKey] = 'old-install-id';
      final files = _MemoryInstallFiles();

      final reset = await reconcileInstall(
        store: store,
        files: files,
        generateId: () => 'fresh-id-1',
      );

      expect(reset, isTrue);
      expect(store.data, {installIdKey: 'fresh-id-1'});
      expect(files.installId, 'fresh-id-1');
      expect(files.deleteCount, 1);

      // Simulate user signing in and storing data after reinstall.
      store.data['auth.session'] = '{"access_token":"new"}';
      files.hasDatabase = true;

      // Second launch: markers match, nothing is deleted.
      final resetAgain = await reconcileInstall(
        store: store,
        files: files,
        generateId: () => 'should-not-be-used',
      );

      expect(resetAgain, isFalse);
      expect(store.data[installIdKey], 'fresh-id-1');
      expect(store.data['auth.session'], '{"access_token":"new"}');
      expect(files.installId, 'fresh-id-1');
      expect(files.hasDatabase, isTrue);
      expect(files.deleteCount, 1);
    });

    test('backup restore: file and local data exist, keychain empty deletes local data and recreates marker',
        () async {
      final dir = await Directory.systemTemp.createTemp('msgr-install-backup-');
      final cacheDir =
          await Directory.systemTemp.createTemp('msgr-install-cache-');
      addTearDown(() async {
        await dir.delete(recursive: true);
        await cacheDir.delete(recursive: true);
      });

      final files = DiskInstallFiles(dir, cacheDirectory: cacheDir);
      await files.writeInstallId('restored-from-backup');
      final dbFile = File(p.join(dir.path, 'messenger_user1.db'))
        ..writeAsStringSync('encrypted-db');
      final walFile = File(p.join(dir.path, 'messenger_user1.db-wal'))
        ..writeAsStringSync('wal');
      final shmFile = File(p.join(dir.path, 'messenger_user1.db-shm'))
        ..writeAsStringSync('shm');
      final journalFile = File(p.join(dir.path, 'messenger_user1.db-journal'))
        ..writeAsStringSync('journal');
      final attDir = Directory(p.join(dir.path, 'attachments', 'user1'))
        ..createSync(recursive: true);
      final attFile = File(p.join(attDir.path, 'abc.enc'))
        ..writeAsStringSync('ciphertext');
      final previewDir =
          Directory(p.join(cacheDir.path, 'attachment_preview', 'user1'))
            ..createSync(recursive: true);
      final previewFile = File(p.join(previewDir.path, 'photo.jpg'))
        ..writeAsStringSync('decrypted-preview');
      // Unrelated OS/plugin files in Application Support / cache must be left alone.
      final otherFile = File(p.join(dir.path, 'other_plugin.plist'))
        ..writeAsStringSync('keep');
      final otherCache = File(p.join(cacheDir.path, 'other_cache.tmp'))
        ..writeAsStringSync('keep');

      final store = MemoryStore();

      final reset = await reconcileInstall(
        store: store,
        files: files,
        generateId: () => 'new-phone-id',
      );

      expect(reset, isTrue);
      expect(dbFile.existsSync(), isFalse);
      expect(walFile.existsSync(), isFalse);
      expect(shmFile.existsSync(), isFalse);
      expect(journalFile.existsSync(), isFalse);
      expect(Directory(p.join(dir.path, 'attachments')).existsSync(), isFalse);
      expect(attFile.existsSync(), isFalse);
      expect(
        Directory(p.join(cacheDir.path, 'attachment_preview')).existsSync(),
        isFalse,
      );
      expect(previewFile.existsSync(), isFalse);
      expect(otherFile.existsSync(), isTrue);
      expect(otherCache.existsSync(), isTrue);
      expect(store.data, {installIdKey: 'new-phone-id'});
      expect(await files.readInstallId(), 'new-phone-id');
    });

    test('both markers exist and match: nothing is touched', () async {
      final log = <String>[];
      final store = _RecordingStore(log)
        ..data[installIdKey] = 'same-id'
        ..data['auth.session'] = '{"access_token":"keep"}';
      final files = _RecordingInstallFiles(log)
        ..installId = 'same-id'
        ..hasDatabase = true;

      final reset = await reconcileInstall(
        store: store,
        files: files,
        generateId: () => 'unused',
      );

      expect(reset, isFalse);
      expect(log, ['store.read', 'files.read']);
      expect(store.data['auth.session'], '{"access_token":"keep"}');
      expect(files.hasDatabase, isTrue);
    });

    test('both markers exist with different values: full wipe in safe order',
        () async {
      final log = <String>[];
      final store = _RecordingStore(log)
        ..data[installIdKey] = 'id-a'
        ..data['auth.device'] = '{"device_id":"d1"}';
      final files = _RecordingInstallFiles(log)
        ..installId = 'id-b'
        ..hasDatabase = true;

      final reset = await reconcileInstall(
        store: store,
        files: files,
        generateId: () => 'id-c',
      );

      expect(reset, isTrue);
      expect(log, [
        'store.read',
        'files.read',
        'store.deleteAll',
        'files.deleteLocalData',
        'store.write',
        'files.write',
      ]);
      expect(store.data, {installIdKey: 'id-c'});
      expect(files.installId, 'id-c');
      expect(files.hasDatabase, isFalse);
    });

    test('empty or whitespace-only markers are treated as missing', () async {
      final store = MemoryStore()
        ..data[installIdKey] = '   '
        ..data['auth.session'] = 'stale';
      final files = _MemoryInstallFiles()..installId = '   ';

      final reset = await reconcileInstall(
        store: store,
        files: files,
        generateId: () => 'clean-id',
      );

      expect(reset, isTrue);
      expect(store.data, {installIdKey: 'clean-id'});
      expect(files.installId, 'clean-id');
    });

    test('transient keychain read error propagates without wiping', () async {
      final log = <String>[];
      final store = _RecordingStore(log)
        ..data[installIdKey] = 'same-id'
        ..data['auth.session'] = 'keep'
        ..failOnRead = true;
      final files = _RecordingInstallFiles(log)
        ..installId = 'same-id'
        ..hasDatabase = true;

      await expectLater(
        reconcileInstall(store: store, files: files),
        throwsStateError,
      );

      expect(log, ['store.read']);
      expect(store.data['auth.session'], 'keep');
      expect(files.hasDatabase, isTrue);
    });

    test('transient file read error propagates without wiping', () async {
      final log = <String>[];
      final store = _RecordingStore(log)
        ..data[installIdKey] = 'same-id'
        ..data['auth.session'] = 'keep';
      final files = _RecordingInstallFiles(log)
        ..installId = 'same-id'
        ..hasDatabase = true
        ..failOnRead = true;

      await expectLater(
        reconcileInstall(store: store, files: files),
        throwsStateError,
      );

      expect(log, ['store.read', 'files.read']);
      expect(store.data['auth.session'], 'keep');
      expect(files.hasDatabase, isTrue);
    });

    group('crash recovery at every step', () {
      test('crash right after keychain deleteAll recovers on next launch',
          () async {
        final store = _RecordingStore([])
          ..data[installIdKey] = 'old'
          ..data['auth.session'] = 'stale';
        final files = _RecordingInstallFiles([])
          ..installId = 'other'
          ..hasDatabase = true
          ..failOnDelete = true;

        await expectLater(
          reconcileInstall(
            store: store,
            files: files,
            generateId: () => 'attempt-1',
          ),
          throwsStateError,
        );
        // Keychain was wiped, local DB still on disk.
        expect(store.data, isEmpty);
        expect(files.hasDatabase, isTrue);

        // Next launch: file delete works, reaches consistent state.
        files.failOnDelete = false;
        final reset = await reconcileInstall(
          store: store,
          files: files,
          generateId: () => 'attempt-2',
        );
        expect(reset, isTrue);
        expect(store.data, {installIdKey: 'attempt-2'});
        expect(files.installId, 'attempt-2');
        expect(files.hasDatabase, isFalse);

        // Subsequent launch is a no-op.
        expect(
          await reconcileInstall(store: store, files: files),
          isFalse,
        );
      });

      test('crash right after deleteLocalData (during keychain write) recovers on next launch',
          () async {
        final store = _RecordingStore([])
          ..data['auth.session'] = 'stale'
          ..failOnWrite = true;
        final files = _RecordingInstallFiles([])
          ..installId = 'old'
          ..hasDatabase = true;

        await expectLater(
          reconcileInstall(
            store: store,
            files: files,
            generateId: () => 'attempt-1',
          ),
          throwsStateError,
        );
        expect(store.data, isEmpty);
        expect(files.installId, isNull);
        expect(files.hasDatabase, isFalse);

        // Next launch: keychain write succeeds, reaches consistent state.
        store.failOnWrite = false;
        final reset = await reconcileInstall(
          store: store,
          files: files,
          generateId: () => 'attempt-2',
        );
        expect(reset, isTrue);
        expect(store.data, {installIdKey: 'attempt-2'});
        expect(files.installId, 'attempt-2');
        expect(
          await reconcileInstall(store: store, files: files),
          isFalse,
        );
      });

      test('crash right after keychain write (during file write) recovers on next launch',
          () async {
        final store = _RecordingStore([])..data['auth.session'] = 'stale';
        final files = _RecordingInstallFiles([])
          ..installId = 'old'
          ..hasDatabase = true
          ..failOnWrite = true;

        await expectLater(
          reconcileInstall(
            store: store,
            files: files,
            generateId: () => 'attempt-1',
          ),
          throwsStateError,
        );
        // Keychain has attempt-1, file is absent.
        expect(store.data, {installIdKey: 'attempt-1'});
        expect(files.installId, isNull);
        expect(files.hasDatabase, isFalse);

        // Next launch: sees missing file, wipes and writes matching pair.
        files.failOnWrite = false;
        final reset = await reconcileInstall(
          store: store,
          files: files,
          generateId: () => 'attempt-2',
        );
        expect(reset, isTrue);
        expect(store.data, {installIdKey: 'attempt-2'});
        expect(files.installId, 'attempt-2');
        expect(
          await reconcileInstall(store: store, files: files),
          isFalse,
        );
      });
    });

    test('default generator produces distinct non-empty ids', () async {
      final store1 = MemoryStore();
      final files1 = _MemoryInstallFiles();
      final store2 = MemoryStore();
      final files2 = _MemoryInstallFiles();

      await reconcileInstall(store: store1, files: files1);
      await reconcileInstall(store: store2, files: files2);

      final id1 = store1.data[installIdKey];
      final id2 = store2.data[installIdKey];
      expect(id1, isNotNull);
      expect(id1, isNotEmpty);
      expect(id1, files1.installId);
      expect(id2, isNotNull);
      expect(id2, isNot(id1));
    });
  });

  group('PlatformSecureStore configuration', () {
    test('disables Android resetOnError and scopes iOS keychain to this device',
        () {
      const storage = PlatformSecureStore.defaultStorage;
      expect(storage.aOptions.toMap()['resetOnError'], 'false');
      expect(
        storage.iOptions.toMap()['accessibility'],
        'first_unlock_this_device',
      );
    });

    test('returning null instead of throwing on read error triggers a wipe',
        () async {
      // Documents why resetOnError MUST be false: a store that swallows a
      // decryption error and returns null is indistinguishable from a missing
      // marker and causes reconcileInstall to wipe all keys and local data.
      final store = _NullOnErrorStore()
        ..data[installIdKey] = 'existing-id'
        ..data['auth.session'] = 'keep'
        ..data['e2ee.keys.active'] = 'keep';
      final files = _MemoryInstallFiles()
        ..installId = 'existing-id'
        ..hasDatabase = true;

      final reset = await reconcileInstall(
        store: store,
        files: files,
        generateId: () => 'wiped-id',
      );

      expect(reset, isTrue);
      expect(store.data, {installIdKey: 'wiped-id'});
      expect(files.hasDatabase, isFalse);
    });
  });

  group('DiskInstallFiles', () {
    test('creates directory if missing and cleans leftover temp marker file',
        () async {
      final parent = await Directory.systemTemp.createTemp('msgr-disk-install-');
      addTearDown(() => parent.delete(recursive: true));

      final appSupport = Directory(p.join(parent.path, 'nested', 'support'));
      final files = DiskInstallFiles(appSupport);
      expect(await files.readInstallId(), isNull);

      await files.writeInstallId('id-1');
      expect(await files.readInstallId(), 'id-1');

      // Simulate an interrupted atomic write leaving install_id.tmp behind.
      final tmp = File(p.join(appSupport.path, 'install_id.tmp'))
        ..writeAsStringSync('partial');
      await files.deleteLocalData();
      expect(tmp.existsSync(), isFalse);
      expect(await files.readInstallId(), isNull);
    });

    test('deleteLocalData removes DBs, sidecars, attachments and previews only',
        () async {
      final dir = await Directory.systemTemp.createTemp('msgr-disk-del-');
      final cache = await Directory.systemTemp.createTemp('msgr-disk-cache-');
      addTearDown(() async {
        await dir.delete(recursive: true);
        await cache.delete(recursive: true);
      });

      final files = DiskInstallFiles(dir, cacheDirectory: cache);
      await files.writeInstallId('marker-1');

      final db1 = File(p.join(dir.path, 'messenger_u1.db'))
        ..writeAsStringSync('db');
      final wal1 = File(p.join(dir.path, 'messenger_u1.db-wal'))
        ..writeAsStringSync('wal');
      final shm1 = File(p.join(dir.path, 'messenger_u1.db-shm'))
        ..writeAsStringSync('shm');
      final journal1 = File(p.join(dir.path, 'messenger_u1.db-journal'))
        ..writeAsStringSync('journal');
      final attFile = File(p.join(dir.path, 'attachments', 'u1', 'a.enc'))
        ..createSync(recursive: true)
        ..writeAsStringSync('enc');
      final previewFile =
          File(p.join(cache.path, 'attachment_preview', 'u1', 'p.jpg'))
            ..createSync(recursive: true)
            ..writeAsStringSync('jpg');
      final unrelatedFile = File(p.join(dir.path, 'other.dat'))
        ..writeAsStringSync('keep');
      final unrelatedDir = Directory(p.join(dir.path, 'other_dir'))
        ..createSync();
      final unrelatedCache = File(p.join(cache.path, 'other.cache'))
        ..writeAsStringSync('keep');

      await files.deleteLocalData();

      expect(db1.existsSync(), isFalse);
      expect(wal1.existsSync(), isFalse);
      expect(shm1.existsSync(), isFalse);
      expect(journal1.existsSync(), isFalse);
      expect(attFile.existsSync(), isFalse);
      expect(Directory(p.join(dir.path, 'attachments')).existsSync(), isFalse);
      expect(previewFile.existsSync(), isFalse);
      expect(
        Directory(p.join(cache.path, 'attachment_preview')).existsSync(),
        isFalse,
      );
      expect(await files.readInstallId(), isNull);
      expect(unrelatedFile.existsSync(), isTrue);
      expect(unrelatedDir.existsSync(), isTrue);
      expect(unrelatedCache.existsSync(), isTrue);
    });

    test('readInstallId returns null when file is absent', () async {
      final dir = await Directory.systemTemp.createTemp('msgr-disk-absent-');
      addTearDown(() => dir.delete(recursive: true));

      final files = DiskInstallFiles(dir);
      expect(await files.readInstallId(), isNull);
    });

    test('readInstallId throws when marker path is a directory and does not wipe',
        () async {
      final dir = await Directory.systemTemp.createTemp('msgr-disk-isdir-');
      addTearDown(() => dir.delete(recursive: true));

      // Creating a directory at the marker path causes readAsString() to throw
      // a FileSystemException (EISDIR), NOT PathNotFoundException.
      Directory(p.join(dir.path, DiskInstallFiles.markerFileName)).createSync();
      final dbFile = File(p.join(dir.path, 'messenger_u1.db'))
        ..writeAsStringSync('keep-db');
      final store = MemoryStore()
        ..data[installIdKey] = 'existing-id'
        ..data['auth.session'] = 'keep-session';
      final files = DiskInstallFiles(dir);

      await expectLater(
        reconcileInstall(store: store, files: files),
        throwsA(isA<FileSystemException>()),
      );

      expect(store.data['auth.session'], 'keep-session');
      expect(store.data[installIdKey], 'existing-id');
      expect(dbFile.existsSync(), isTrue);
    });
  });

  group('buildAppRoot startup error recovery', () {
    testWidgets('shows error screen when guard throws and mounts app after retry succeeds',
        (tester) async {
      const s = StringsEn();
      var attempts = 0;
      var shouldFail = true;
      var builtAppCount = 0;

      final root = await buildAppRoot(
        reconcile: () async {
          attempts++;
          if (shouldFail) throw StateError('keychain locked');
        },
        buildApp: () {
          builtAppCount++;
          return const MaterialApp(
            home: Scaffold(body: Text('normal-app-ready')),
          );
        },
      );

      await tester.pumpWidget(root);
      await tester.pumpAndSettle();

      expect(attempts, 1);
      expect(builtAppCount, 0);
      expect(find.text(s.startupStorageErrorTitle), findsOneWidget);
      expect(find.text(s.startupStorageErrorBody), findsOneWidget);
      expect(find.text(s.retry), findsOneWidget);
      expect(find.text('normal-app-ready'), findsNothing);

      // Retry while guard still fails: stays on error screen.
      await tester.tap(find.text(s.retry));
      await tester.pumpAndSettle();

      expect(attempts, 2);
      expect(builtAppCount, 0);
      expect(find.text(s.startupStorageErrorTitle), findsOneWidget);
      expect(find.text('normal-app-ready'), findsNothing);

      // Retry after guard succeeds: mounts the normal app.
      shouldFail = false;
      await tester.tap(find.text(s.retry));
      await tester.pumpAndSettle();

      expect(attempts, 3);
      expect(builtAppCount, 1);
      expect(find.text('normal-app-ready'), findsOneWidget);
      expect(find.text(s.startupStorageErrorTitle), findsNothing);
    });

    testWidgets('disables Retry while reconcile is in flight and suppresses duplicate taps',
        (tester) async {
      const s = StringsEn();
      var attempts = 0;
      Completer<void>? inFlight;

      final root = await buildAppRoot(
        reconcile: () {
          attempts++;
          if (attempts == 1) return Future<void>.error(StateError('locked'));
          inFlight = Completer<void>();
          return inFlight!.future;
        },
        buildApp: () => const MaterialApp(
          home: Scaffold(body: Text('normal-app-ready')),
        ),
      );

      await tester.pumpWidget(root);
      await tester.pumpAndSettle();

      // Start retry and keep it in flight.
      await tester.tap(find.text(s.retry));
      await tester.pump();
      expect(attempts, 2);

      // Button must be disabled while busy; tapping again does not re-run.
      final button = tester.widget<FilledButton>(find.byType(FilledButton));
      expect(button.onPressed, isNull);
      await tester.tap(find.text(s.retry), warnIfMissed: false);
      await tester.pump();
      expect(attempts, 2);

      // Complete retry: mounts normal app.
      inFlight!.complete();
      await tester.pumpAndSettle();
      expect(find.text('normal-app-ready'), findsOneWidget);
    });

    testWidgets('mounts normal app directly on first-try success and when reconcile is null',
        (tester) async {
      var calls = 0;
      final root1 = await buildAppRoot(
        reconcile: () async => calls++,
        buildApp: () => const MaterialApp(
          home: Scaffold(body: Text('ready-1')),
        ),
      );
      await tester.pumpWidget(root1);
      expect(calls, 1);
      expect(find.text('ready-1'), findsOneWidget);

      final root2 = await buildAppRoot(
        reconcile: null,
        buildApp: () => const MaterialApp(
          home: Scaffold(body: Text('ready-2')),
        ),
      );
      await tester.pumpWidget(root2);
      expect(find.text('ready-2'), findsOneWidget);
    });

    testWidgets('auto-retries reconcile on AppLifecycleState.resumed without '
        'double-running or rebuilding cached app', (tester) async {
      var attempts = 0;
      var builds = 0;
      Completer<void>? inFlight;
      final root = await buildAppRoot(
        reconcile: () async {
          attempts++;
          if (attempts == 1) throw StateError('keychain locked in background');
          if (attempts == 2) {
            inFlight = Completer<void>();
            await inFlight!.future;
          }
        },
        buildApp: () {
          builds++;
          return const MaterialApp(
            home: Scaffold(body: Text('resumed-app-ready')),
          );
        },
      );

      await tester.pumpWidget(root);
      await tester.pumpAndSettle();
      expect(attempts, 1);
      expect(find.text('resumed-app-ready'), findsNothing);

      // Returning to foreground triggers an automatic retry.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(attempts, 2);

      // Another resumed while busy does not start a second reconcile.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(attempts, 2);

      // Complete retry: mounts normal app once.
      inFlight!.complete();
      await tester.pumpAndSettle();
      expect(find.text('resumed-app-ready'), findsOneWidget);
      expect(builds, 1);

      // Subsequent resumed events do not re-run reconcile or rebuild _app.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(attempts, 2);
      expect(builds, 1);
    });

    testWidgets('Android: after 3 failed retries, reset action appears; cancel '
        'wipes nothing; confirm resets and mounts app', (tester) async {
      final s = const StringsEn();
      var reconcileCalls = 0;
      var resetCalls = 0;

      final root = await buildAppRoot(
        reconcile: () async {
          reconcileCalls++;
          throw StateError('android keystore broken');
        },
        resetInstall: () async {
          resetCalls++;
        },
        allowReset: true,
        buildApp: () => const MaterialApp(
          home: Scaffold(body: Text('fresh-app-started')),
        ),
      );

      await tester.pumpWidget(root);
      await tester.pumpAndSettle();
      expect(reconcileCalls, 1);
      expect(find.text(s.startupResetDataAction), findsNothing);

      // 1st and 2nd failed retries: reset action still hidden.
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.text(s.retry));
        await tester.pumpAndSettle();
        expect(find.text(s.startupResetDataAction), findsNothing);
      }
      expect(reconcileCalls, 3);

      // 3rd failed retry: reset action appears.
      await tester.tap(find.text(s.retry));
      await tester.pumpAndSettle();
      expect(reconcileCalls, 4);
      expect(find.text(s.startupResetDataAction), findsOneWidget);

      // Tap reset -> Cancel: nothing is wiped, still on error screen.
      await tester.tap(find.text(s.startupResetDataAction));
      await tester.pumpAndSettle();
      expect(find.text(s.startupResetDataTitle), findsOneWidget);
      expect(find.text(s.startupResetDataBody), findsOneWidget);
      await tester.tap(find.text(s.cancel));
      await tester.pumpAndSettle();
      expect(resetCalls, 0);
      expect(find.text('fresh-app-started'), findsNothing);

      // Tap reset -> Confirm: runs resetInstall and mounts normal app.
      await tester.tap(find.text(s.startupResetDataAction));
      await tester.pumpAndSettle();
      // AppLifecycleState.resumed while dialog is open must not trigger retry
      // or race with user confirmation.
      final callsBeforeResume = reconcileCalls;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(reconcileCalls, callsBeforeResume);
      await tester.tap(find.text(s.startupResetDataConfirm));
      await tester.pumpAndSettle();
      expect(resetCalls, 1);
      expect(find.text('fresh-app-started'), findsOneWidget);
    });

    testWidgets('iOS / non-Android: reset action never appears even after 3+ '
        'failed retries', (tester) async {
      final s = const StringsEn();
      final root = await buildAppRoot(
        reconcile: () async => throw StateError('keychain locked'),
        resetInstall: () async {},
        allowReset: false,
        buildApp: () => const MaterialApp(
          home: Scaffold(body: Text('ready')),
        ),
      );

      await tester.pumpWidget(root);
      await tester.pumpAndSettle();
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.text(s.retry));
        await tester.pumpAndSettle();
      }
      expect(find.text(s.startupResetDataAction), findsNothing);
    });
  });

  test('resetInstall wipes store and local files and writes new paired marker',
      () async {
    final log = <String>[];
    final store = _RecordingStore(log)
      ..data[installIdKey] = 'old'
      ..data['auth.session'] = '{"access_token":"old"}';
    final files = _RecordingInstallFiles(log)
      ..installId = 'old'
      ..hasDatabase = true;

    await resetInstall(
      store: store,
      files: files,
      generateId: () => 'fresh-reset-id',
    );

    expect(log, [
      'store.deleteAll',
      'files.deleteLocalData',
      'store.write',
      'files.write',
    ]);
    expect(store.data, {installIdKey: 'fresh-reset-id'});
    expect(files.installId, 'fresh-reset-id');
    expect(files.hasDatabase, isFalse);
  });
}

class _NullOnErrorStore extends MemoryStore {
  @override
  Future<String?> read(String key) async {
    // Simulates Android resetOnError: true silently deleting the entry and
    // returning null when Keystore decryption fails.
    data.remove(key);
    return null;
  }
}

class _MemoryInstallFiles implements InstallFiles {
  String? installId;
  bool hasDatabase = false;
  int deleteCount = 0;

  @override
  Future<String?> readInstallId() async => installId;

  @override
  Future<void> writeInstallId(String id) async {
    installId = id;
  }

  @override
  Future<void> deleteLocalData() async {
    deleteCount++;
    installId = null;
    hasDatabase = false;
  }
}

class _RecordingStore extends MemoryStore {
  _RecordingStore(this.log);

  final List<String> log;
  bool failOnRead = false;
  bool failOnWrite = false;

  @override
  Future<String?> read(String key) async {
    log.add('store.read');
    if (failOnRead) throw StateError('keychain locked');
    return super.read(key);
  }

  @override
  Future<void> write(String key, String? value) async {
    log.add('store.write');
    if (failOnWrite) throw StateError('keychain write failed');
    return super.write(key, value);
  }

  @override
  Future<void> deleteAll() async {
    log.add('store.deleteAll');
    return super.deleteAll();
  }
}

class _RecordingInstallFiles implements InstallFiles {
  _RecordingInstallFiles(this.log);

  final List<String> log;
  String? installId;
  bool hasDatabase = false;
  bool failOnRead = false;
  bool failOnDelete = false;
  bool failOnWrite = false;

  @override
  Future<String?> readInstallId() async {
    log.add('files.read');
    if (failOnRead) throw StateError('io error');
    return installId;
  }

  @override
  Future<void> writeInstallId(String id) async {
    log.add('files.write');
    if (failOnWrite) throw StateError('disk full');
    installId = id;
  }

  @override
  Future<void> deleteLocalData() async {
    log.add('files.deleteLocalData');
    if (failOnDelete) throw StateError('delete failed');
    installId = null;
    hasDatabase = false;
  }
}
