import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_sqlcipher/sqflite.dart' as cipher;
import 'package:sqflite_sqlcipher/sqlite_api.dart';

import 'secure_store.dart';

/// One schema migration step bringing the database from `version - 1` to
/// [DbMigrationStep.version].
///
/// Runs inside sqflite's exclusive open transaction together with updating
/// `PRAGMA user_version`, so any thrown error rolls back every step and leaves
/// the database at its previous version.
typedef DbMigration = Future<void> Function(Database db);

/// A versioned schema migration step.
class DbMigrationStep {
  const DbMigrationStep(this.version, this.migrate);

  /// Target schema version produced by this step (`>= 2`).
  final int version;
  final DbMigration migrate;
}

/// Opens a database file. Production: SQLCipher with [password].
/// Tests: plain SQLite through sqflite_common_ffi (password ignored).
typedef DbOpener = Future<Database> Function(
  String path,
  String password, {
  required int version,
  required OnDatabaseCreateFn onCreate,
  OnDatabaseVersionChangeFn? onUpgrade,
  OnDatabaseVersionChangeFn? onDowngrade,
});

Future<Database> openSqlCipher(
  String path,
  String password, {
  required int version,
  required OnDatabaseCreateFn onCreate,
  OnDatabaseVersionChangeFn? onUpgrade,
  OnDatabaseVersionChangeFn? onDowngrade,
}) =>
    cipher.openDatabase(
      path,
      password: password,
      version: version,
      onCreate: onCreate,
      onUpgrade: onUpgrade,
      onDowngrade: onDowngrade,
    );

/// Thrown when an existing local database file has a schema version newer than
/// this version of the app supports. The database is neither modified nor
/// deleted; the user must update the app to open it.
class UnsupportedDbVersion implements Exception {
  const UnsupportedDbVersion({required this.found, required this.expected});

  final int found;
  final int expected;

  @override
  String toString() =>
      'UnsupportedDbVersion: database version $found is newer than '
      'supported version $expected; update the app';
}

/// Thrown when migrating an existing local database from [fromVersion] to
/// [toVersion] fails at [failedVersion]. sqflite rolls back the open
/// transaction, leaving the database at [fromVersion] with its data intact.
class DbMigrationFailed implements Exception {
  const DbMigrationFailed({
    required this.fromVersion,
    required this.toVersion,
    required this.failedVersion,
    required this.cause,
  });

  final int fromVersion;
  final int toVersion;
  final int failedVersion;
  final Object cause;

  @override
  String toString() =>
      'DbMigrationFailed: failed to migrate database from version '
      '$fromVersion to $toVersion at step $failedVersion: $cause';
}

/// The account's local encrypted database: Signal protocol state, contacts,
/// conversations, messages, groups, attachments, the outbox of prepared
/// ciphertexts and processed envelope ids.
///
/// One file per account. The 256-bit key is random and lives in secure storage
/// (Keychain / Android Keystore), never next to the file.
///
/// Schema [version] 1 is frozen: every schema change must bump [version], add
/// the corresponding [DbMigrationStep] to [migrations], and add a test
/// migrating a populated database from the previous version. Fresh databases
/// create version 1 and run the same [migrations] in order so fresh and
/// upgraded schemas stay identical.
class AppDb {
  AppDb._(this.db);
  final Database db;

  static const version = 1;

  /// Ordered schema migration steps for versions `2..version`.
  /// Version 1 is created by [_createV1] and is frozen.
  static const List<DbMigrationStep> migrations = <DbMigrationStep>[];

  /// The incoming statuses counted as unread (and shown with a badge).
  static const unreadStatuses = "('received', 'undecryptable', 'unsupported')";

  /// Verifies that [steps] form a contiguous, duplicate-free, ascending
  /// sequence covering `2..targetVersion`.
  static void validateMigrations(
    int targetVersion,
    List<DbMigrationStep> steps,
  ) {
    if (targetVersion < 1) {
      throw ArgumentError.value(
        targetVersion,
        'targetVersion',
        'must be >= 1',
      );
    }
    final seen = <int>{};
    var previous = 1;
    for (final step in steps) {
      if (step.version <= 1) {
        throw ArgumentError(
          'Invalid migration version ${step.version}: version 1 is frozen',
        );
      }
      if (!seen.add(step.version)) {
        throw ArgumentError(
          'Duplicate migration step for version ${step.version}',
        );
      }
      if (step.version > targetVersion) {
        throw ArgumentError(
          'Migration version ${step.version} exceeds target version '
          '$targetVersion',
        );
      }
      if (step.version < previous) {
        throw ArgumentError(
          'Migrations must be ordered ascending (got ${step.version} after '
          '$previous)',
        );
      }
      previous = step.version;
    }
    for (var v = 2; v <= targetVersion; v++) {
      if (!seen.contains(v)) {
        throw ArgumentError('Missing migration step for version $v');
      }
    }
  }

  static Future<AppDb> open({
    required String userId,
    required KeyValueStore secrets,
    DbOpener opener = openSqlCipher,
    String? directory,
    @visibleForTesting int schemaVersion = version,
    @visibleForTesting List<DbMigrationStep> migrationSteps = migrations,
  }) async {
    validateMigrations(schemaVersion, migrationSteps);
    final keyName = 'db.key.$userId';
    var key = await secrets.read(keyName);
    if (key == null) {
      final r = Random.secure();
      key = base64Encode(List.generate(32, (_) => r.nextInt(256)));
      await secrets.write(keyName, key);
    }
    final dir = directory ?? (await getApplicationSupportDirectory()).path;
    final db = await opener(
      p.join(dir, 'messenger_$userId.db'),
      key,
      version: schemaVersion,
      onCreate: (db, newVersion) async {
        await _createV1(db);
        await _runMigrations(
          db,
          fromVersion: 1,
          toVersion: newVersion,
          steps: migrationSteps,
        );
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 1) {
          throw DbMigrationFailed(
            fromVersion: oldVersion,
            toVersion: newVersion,
            failedVersion: oldVersion,
            cause: StateError('Unsupported schema version $oldVersion'),
          );
        }
        await _runMigrations(
          db,
          fromVersion: oldVersion,
          toVersion: newVersion,
          steps: migrationSteps,
        );
      },
      onDowngrade: _newerVersion,
    );
    return AppDb._(db);
  }

  static Future<void> _newerVersion(
      Database db, int oldVersion, int newVersion) async {
    throw UnsupportedDbVersion(found: oldVersion, expected: newVersion);
  }

  static Future<void> _runMigrations(
    Database db, {
    required int fromVersion,
    required int toVersion,
    required List<DbMigrationStep> steps,
  }) async {
    for (final step in steps) {
      if (step.version <= fromVersion) continue;
      if (step.version > toVersion) break;
      try {
        await step.migrate(db);
      } on Object catch (e) {
        throw DbMigrationFailed(
          fromVersion: fromVersion,
          toVersion: toVersion,
          failedVersion: step.version,
          cause: e,
        );
      }
    }
  }

  /// Frozen schema for version 1. Do not modify in place; bump [version] and
  /// append a [DbMigrationStep] to [migrations] instead.
  static Future<void> _createV1(Database db) async {
    final b = db.batch();

    // ---- Signal protocol state
    b.execute('CREATE TABLE kv (key TEXT PRIMARY KEY, value BLOB NOT NULL)');
    b.execute('CREATE TABLE prekeys (id INTEGER PRIMARY KEY, record BLOB NOT NULL)');
    // retired_at: when a signed or last-resort Kyber prekey was replaced on
    // the server (ms since epoch; NULL = current). Kept for a grace period.
    b.execute('''CREATE TABLE signed_prekeys (
      id INTEGER PRIMARY KEY,
      record BLOB NOT NULL,
      retired_at INTEGER
    )''');
    b.execute(
        'CREATE TABLE sessions (address TEXT PRIMARY KEY, record BLOB NOT NULL)');
    b.execute(
        'CREATE TABLE identities (address TEXT PRIMARY KEY, key BLOB NOT NULL)');
    b.execute('''CREATE TABLE kyber_prekeys (
      id INTEGER PRIMARY KEY,
      record BLOB NOT NULL,
      is_last_resort INTEGER NOT NULL DEFAULT 0,
      retired_at INTEGER
    )''');
    // (kyber_id, signed prekey id, base key) of PreKey messages that used a
    // last-resort Kyber prekey: the same base key is rejected a second time.
    b.execute('''CREATE TABLE kyber_used_base_keys (
      kyber_id INTEGER NOT NULL,
      ec_prekey_id INTEGER NOT NULL,
      base_key BLOB NOT NULL,
      PRIMARY KEY (kyber_id, ec_prekey_id, base_key)
    )''');
    b.execute('''CREATE TABLE sender_keys (
      sender TEXT NOT NULL,
      distribution_id TEXT NOT NULL,
      record BLOB NOT NULL,
      PRIMARY KEY (sender, distribution_id)
    )''');

    // ---- Contacts.
    // identity_key: the current one from the server.
    // verified_key: the one the user trusts (first seen, or confirmed after a change).
    // verified_at: when the user compared the safety number of verified_key
    // (NULL = not verified); cleared by trigger whenever verified_key changes.
    // conflict_device_id / conflict_identity_key / conflict_kind: pending
    // device conflict (`other_user` | `unverified` | `same_key`).
    // rejected_device_id / rejected_key / rejected_held: refused key state.
    b.execute('''CREATE TABLE contacts (
      user_id TEXT PRIMARY KEY,
      display_name TEXT NOT NULL,
      device_id TEXT,
      identity_key BLOB,
      verified_key BLOB,
      since TEXT NOT NULL,
      conflict_device_id TEXT,
      conflict_identity_key BLOB,
      verified_at INTEGER,
      rejected_device_id TEXT,
      rejected_key BLOB,
      rejected_held INTEGER NOT NULL DEFAULT 0,
      conflict_kind TEXT,
      deleted_at INTEGER
    )''');
    b.execute('''CREATE TRIGGER contacts_verified_key_changed
      AFTER UPDATE OF verified_key ON contacts
      WHEN NEW.verified_key IS NOT OLD.verified_key
      BEGIN
        UPDATE contacts SET verified_at = NULL WHERE user_id = NEW.user_id;
      END''');

    // ---- Conversations: direct (`direct:<peer_user_id>`) and group
    // (`group:<group_id>`). last_message_id and unread_count are denormalized
    // from messages in the same transaction as message writes.
    b.execute('''CREATE TABLE conversations (
      id TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      peer_user_id TEXT,
      last_message_id TEXT,
      last_activity INTEGER,
      unread_count INTEGER NOT NULL DEFAULT 0,
      muted_until INTEGER,
      pinned_at INTEGER,
      created_at INTEGER NOT NULL,
      group_id TEXT
    )''');
    b.execute('CREATE UNIQUE INDEX conversations_direct_peer '
        "ON conversations (peer_user_id) WHERE kind = 'direct'");
    b.execute('CREATE UNIQUE INDEX conversations_group '
        "ON conversations (group_id) WHERE kind = 'group'");

    // ---- Messages.
    // seq: local order, assigned when first written on this device
    // (AUTOINCREMENT: monotonic, never reused); history is sorted and paged by it.
    // sent_at is the sender's clock, for display only.
    // sender_user_id: NULL for this account's messages.
    // status: pending | sent | read | failed | blocked | unreachable | noPqKeys
    // (outgoing), received | undecryptable | unsupported | deferred (incoming).
    b.execute('''CREATE TABLE messages (
      seq INTEGER PRIMARY KEY AUTOINCREMENT,
      id TEXT NOT NULL UNIQUE,
      conversation_id TEXT NOT NULL,
      sender_user_id TEXT,
      outgoing INTEGER NOT NULL,
      body TEXT NOT NULL,
      sent_at INTEGER NOT NULL,
      status TEXT NOT NULL,
      read_at INTEGER,
      undelivered_count INTEGER NOT NULL DEFAULT 0
    )''');
    b.execute('CREATE INDEX messages_conversation '
        'ON messages (conversation_id, seq)');
    b.execute('CREATE INDEX messages_unread ON messages (conversation_id) '
        'WHERE outgoing = 0 AND read_at IS NULL AND status IN $unreadStatuses');

    // ---- Prepared ciphertexts (direct and group). A retry must resend
    // exactly these bytes with the same client_message_id (server-side dedup).
    // Direct rows have peer/device_id; group rows have group_id/group_version
    // and NULL peer/device_id. attachment_ids is a JSON array of committed
    // attachment ids reused on every outbox retry.
    b.execute('''CREATE TABLE outbox (
      client_message_id TEXT PRIMARY KEY,
      message_id TEXT NOT NULL,
      peer TEXT,
      device_id TEXT,
      group_id TEXT,
      group_version INTEGER,
      skdm_group_id TEXT,
      skdm_distribution_id TEXT,
      ciphertext BLOB NOT NULL,
      created_at INTEGER NOT NULL,
      silent INTEGER NOT NULL DEFAULT 0,
      attachment_ids TEXT
    )''');

    // ---- Group membership, devices, invites, sender-key bookkeeping and
    // deferred group messages.
    b.execute('''CREATE TABLE device_owners (
      device_id TEXT PRIMARY KEY,
      user_id TEXT NOT NULL
    )''');
    b.execute('''CREATE TABLE contact_devices (
      user_id TEXT NOT NULL,
      device_id TEXT NOT NULL,
      identity_key BLOB NOT NULL,
      first_seen INTEGER NOT NULL,
      PRIMARY KEY (user_id, device_id)
    )''');
    b.execute('''CREATE TABLE groups (
      group_id TEXT PRIMARY KEY,
      name TEXT NOT NULL DEFAULT '',
      name_version INTEGER NOT NULL DEFAULT 0,
      version INTEGER NOT NULL DEFAULT 0,
      owner_id TEXT NOT NULL,
      closed INTEGER NOT NULL DEFAULT 0,
      my_role TEXT,
      my_joined_version INTEGER,
      state_cursor TEXT,
      my_distribution_id TEXT
    )''');
    b.execute('''CREATE TABLE group_members (
      group_id TEXT NOT NULL,
      user_id TEXT NOT NULL,
      display_name TEXT NOT NULL DEFAULT '',
      role TEXT NOT NULL,
      joined_version INTEGER NOT NULL DEFAULT 0,
      rejected_devices INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (group_id, user_id)
    )''');
    b.execute('''CREATE TABLE group_member_devices (
      group_id TEXT NOT NULL,
      user_id TEXT NOT NULL,
      device_id TEXT NOT NULL,
      identity_key BLOB,
      PRIMARY KEY (group_id, user_id, device_id)
    )''');
    b.execute('CREATE INDEX group_member_devices_by_device '
        'ON group_member_devices (device_id)');
    b.execute('''CREATE TABLE group_owner_history (
      group_id TEXT NOT NULL,
      from_version INTEGER NOT NULL,
      owner_id TEXT NOT NULL,
      PRIMARY KEY (group_id, from_version)
    )''');
    b.execute('''CREATE TABLE group_invites (
      invite_id TEXT PRIMARY KEY,
      group_id TEXT NOT NULL,
      inviter_id TEXT NOT NULL,
      inviter_name TEXT NOT NULL,
      group_name TEXT,
      status TEXT NOT NULL,
      payload BLOB,
      created_at TEXT NOT NULL
    )''');
    b.execute('''CREATE TABLE group_remote_sender_keys (
      group_id TEXT NOT NULL,
      sender_user_id TEXT NOT NULL,
      sender_device_id TEXT NOT NULL,
      distribution_id TEXT NOT NULL,
      received_at INTEGER NOT NULL,
      PRIMARY KEY (group_id, sender_user_id, sender_device_id, distribution_id)
    )''');
    b.execute('''CREATE TABLE group_skdm_sent (
      group_id TEXT NOT NULL,
      distribution_id TEXT NOT NULL,
      recipient_user_id TEXT NOT NULL,
      recipient_device_id TEXT NOT NULL,
      PRIMARY KEY (group_id, distribution_id, recipient_device_id)
    )''');
    b.execute('''CREATE TABLE group_pending_messages (
      seq INTEGER PRIMARY KEY AUTOINCREMENT,
      envelope_id TEXT NOT NULL UNIQUE,
      group_id TEXT NOT NULL,
      group_version INTEGER NOT NULL,
      sender_user_id TEXT NOT NULL,
      sender_device_id TEXT NOT NULL,
      message_id TEXT NOT NULL,
      version INTEGER NOT NULL,
      ciphertext BLOB NOT NULL,
      accepted_at TEXT NOT NULL
    )''');
    b.execute('CREATE INDEX group_pending_by_sender '
        'ON group_pending_messages (group_id, sender_device_id, seq)');

    // ---- Envelopes already stored (dedup when an ACK was lost).
    b.execute('CREATE TABLE seen_envelopes (envelope_id TEXT PRIMARY KEY)');

    // ---- Unknown/failed/hidden envelopes parked locally so they don't clog
    // the server queue.
    b.execute('''CREATE TABLE pending_envelopes (
      envelope_id TEXT PRIMARY KEY,
      kind TEXT NOT NULL,
      raw_json TEXT NOT NULL,
      received_at INTEGER NOT NULL
    )''');

    // ---- Envelopes that arrived under an unconfirmed key, kept whole until
    // the user decides. Each holds its place in history via a hidden `deferred`
    // row in `messages` (`message_id`).
    b.execute('''CREATE TABLE deferred_envelopes (
      envelope_id TEXT PRIMARY KEY,
      user_id TEXT NOT NULL,
      device_id TEXT NOT NULL,
      identity_key BLOB NOT NULL,
      message_id TEXT NOT NULL UNIQUE,
      raw_json TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      signed_prekey_id INTEGER,
      kyber_prekey_id INTEGER,
      prekey_id INTEGER,
      received_while_blocked INTEGER NOT NULL DEFAULT 0
    )''');
    b.execute('CREATE INDEX deferred_envelopes_by_user '
        'ON deferred_envelopes (user_id)');

    // ---- E2EE attachment metadata, keys, relative local ciphertext filename,
    // and resumable upload / download state (1:1 and group).
    b.execute('''CREATE TABLE attachments (
      message_id TEXT PRIMARY KEY,
      conversation_id TEXT NOT NULL,
      outgoing INTEGER NOT NULL,
      attachment_id TEXT,
      key BLOB NOT NULL,
      digest BLOB NOT NULL,
      size INTEGER NOT NULL,
      padded_size INTEGER NOT NULL,
      ciphertext_size INTEGER NOT NULL,
      name TEXT NOT NULL,
      mime TEXT NOT NULL,
      kind TEXT NOT NULL,
      width INTEGER,
      height INTEGER,
      duration_ms INTEGER,
      local_path TEXT,
      transfer_state TEXT NOT NULL,
      upload_id TEXT,
      upload_url TEXT,
      upload_headers TEXT,
      url_expires_at INTEGER,
      upload_expires_at INTEGER,
      attachment_expires_at INTEGER,
      bytes_transferred INTEGER NOT NULL DEFAULT 0,
      error_code TEXT,
      created_at INTEGER NOT NULL
    )''');
    b.execute('CREATE INDEX attachments_by_conversation '
        'ON attachments (conversation_id)');
    b.execute('CREATE INDEX attachments_by_state '
        'ON attachments (transfer_state)');

    // ---- Blocked users (synced from GET /v1/blocks, independent of contacts
    // so non-contact shared group members can be blocked too).
    b.execute('''CREATE TABLE blocked_users (
      user_id TEXT PRIMARY KEY,
      display_name TEXT NOT NULL DEFAULT '',
      blocked_at INTEGER NOT NULL
    )''');

    // ---- Local sync markers (e.g. whether the block list has been synced at
    // least once for this database).
    b.execute('''CREATE TABLE sync_state (
      key TEXT PRIMARY KEY,
      value TEXT NOT NULL
    )''');

    await b.commit(noResult: true);
  }

  Future<void> close() => db.close();
}
