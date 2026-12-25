import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/storage/app_db.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/test_db.dart';

/// Column definition from `PRAGMA table_info`.
typedef _Col = ({
  String type,
  int notnull,
  String? dfltValue,
  int pk,
});

/// Explicit (`CREATE [UNIQUE] INDEX`) index definition.
/// `columns` is comma-joined in index order so Dart record equality compares
/// values rather than list identity.
typedef _ExplicitIndex = ({
  int unique,
  int partial,
  String columns,
  String? where,
});

/// Autoindex (`PRIMARY KEY` / `UNIQUE` constraint) definition.
typedef _AutoIndex = ({
  int unique,
  String origin,
  String columns,
});

typedef _Trigger = ({
  String table,
  String sql,
});

/// Reference schema snapshot of a fresh v10 database captured on `origin/main`
/// (`a44b21e`) before collapsing migrations into schema v1.
///
/// Compared structurally (column order and formatting of `CREATE TABLE` SQL
/// may differ because `ALTER TABLE` steps are gone).
const Map<String, Map<String, _Col>> _v10Tables = {
  'attachments': {
    'message_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'conversation_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'outgoing': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'attachment_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'key': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
    'digest': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
    'size': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'padded_size': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'ciphertext_size': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'name': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'mime': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'kind': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'width': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'height': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'duration_ms': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'local_path': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'transfer_state': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'upload_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'upload_url': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'upload_headers': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'url_expires_at': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'upload_expires_at': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'attachment_expires_at': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'bytes_transferred': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
    'error_code': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'created_at': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
  },
  'blocked_users': {
    'user_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'display_name': (type: 'TEXT', notnull: 1, dfltValue: "''", pk: 0),
    'blocked_at': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
  },
  'contact_devices': {
    'user_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 1),
    'device_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 2),
    'identity_key': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
    'first_seen': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
  },
  'contacts': {
    'user_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'display_name': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'device_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'identity_key': (type: 'BLOB', notnull: 0, dfltValue: null, pk: 0),
    'verified_key': (type: 'BLOB', notnull: 0, dfltValue: null, pk: 0),
    'since': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'conflict_device_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'conflict_identity_key': (type: 'BLOB', notnull: 0, dfltValue: null, pk: 0),
    'verified_at': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'rejected_device_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'rejected_key': (type: 'BLOB', notnull: 0, dfltValue: null, pk: 0),
    'rejected_held': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
    'conflict_kind': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'deleted_at': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
  },
  'conversations': {
    'id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'kind': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'peer_user_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'last_message_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'last_activity': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'unread_count': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
    'muted_until': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'pinned_at': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'created_at': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'group_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
  },
  'deferred_envelopes': {
    'envelope_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'user_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'device_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'identity_key': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
    'message_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'raw_json': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'created_at': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'signed_prekey_id': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'kyber_prekey_id': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'prekey_id': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'received_while_blocked': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
  },
  'device_owners': {
    'device_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'user_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
  },
  'group_invites': {
    'invite_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'group_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'inviter_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'inviter_name': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'group_name': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'status': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'payload': (type: 'BLOB', notnull: 0, dfltValue: null, pk: 0),
    'created_at': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
  },
  'group_member_devices': {
    'group_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 1),
    'user_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 2),
    'device_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 3),
    'identity_key': (type: 'BLOB', notnull: 0, dfltValue: null, pk: 0),
  },
  'group_members': {
    'group_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 1),
    'user_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 2),
    'display_name': (type: 'TEXT', notnull: 1, dfltValue: "''", pk: 0),
    'role': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'joined_version': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
    'rejected_devices': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
  },
  'group_owner_history': {
    'group_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 1),
    'from_version': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 2),
    'owner_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
  },
  'group_pending_messages': {
    'seq': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 1),
    'envelope_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'group_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'group_version': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'sender_user_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'sender_device_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'message_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'version': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'ciphertext': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
    'accepted_at': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
  },
  'group_remote_sender_keys': {
    'group_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 1),
    'sender_user_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 2),
    'sender_device_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 3),
    'distribution_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 4),
    'received_at': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
  },
  'group_skdm_sent': {
    'group_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 1),
    'distribution_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 2),
    'recipient_user_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'recipient_device_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 3),
  },
  'groups': {
    'group_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'name': (type: 'TEXT', notnull: 1, dfltValue: "''", pk: 0),
    'name_version': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
    'version': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
    'owner_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'closed': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
    'my_role': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'my_joined_version': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'state_cursor': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'my_distribution_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
  },
  'identities': {
    'address': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'key': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
  },
  'kv': {
    'key': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'value': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
  },
  'kyber_prekeys': {
    'id': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 1),
    'record': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
    'is_last_resort': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
    'retired_at': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
  },
  'kyber_used_base_keys': {
    'kyber_id': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 1),
    'ec_prekey_id': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 2),
    'base_key': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 3),
  },
  'messages': {
    'seq': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 1),
    'id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'conversation_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'sender_user_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'outgoing': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'body': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'sent_at': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'status': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'read_at': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'undelivered_count': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
  },
  'outbox': {
    'client_message_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'message_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'peer': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'device_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'group_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'group_version': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
    'skdm_group_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'skdm_distribution_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
    'ciphertext': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
    'created_at': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
    'silent': (type: 'INTEGER', notnull: 1, dfltValue: '0', pk: 0),
    'attachment_ids': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 0),
  },
  'pending_envelopes': {
    'envelope_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'kind': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'raw_json': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
    'received_at': (type: 'INTEGER', notnull: 1, dfltValue: null, pk: 0),
  },
  'prekeys': {
    'id': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 1),
    'record': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
  },
  'seen_envelopes': {
    'envelope_id': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
  },
  'sender_keys': {
    'sender': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 1),
    'distribution_id': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 2),
    'record': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
  },
  'sessions': {
    'address': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'record': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
  },
  'signed_prekeys': {
    'id': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 1),
    'record': (type: 'BLOB', notnull: 1, dfltValue: null, pk: 0),
    'retired_at': (type: 'INTEGER', notnull: 0, dfltValue: null, pk: 0),
  },
  'sync_state': {
    'key': (type: 'TEXT', notnull: 0, dfltValue: null, pk: 1),
    'value': (type: 'TEXT', notnull: 1, dfltValue: null, pk: 0),
  },
};

const Map<String, Map<String, _ExplicitIndex>> _v10ExplicitIndexes = {
  'attachments': {
    'attachments_by_conversation': (
      unique: 0,
      partial: 0,
      columns: 'conversation_id',
      where: null,
    ),
    'attachments_by_state': (
      unique: 0,
      partial: 0,
      columns: 'transfer_state',
      where: null,
    ),
  },
  'conversations': {
    'conversations_direct_peer': (
      unique: 1,
      partial: 1,
      columns: 'peer_user_id',
      where: "kind = 'direct'",
    ),
    'conversations_group': (
      unique: 1,
      partial: 1,
      columns: 'group_id',
      where: "kind = 'group'",
    ),
  },
  'deferred_envelopes': {
    'deferred_envelopes_by_user': (
      unique: 0,
      partial: 0,
      columns: 'user_id',
      where: null,
    ),
  },
  'group_member_devices': {
    'group_member_devices_by_device': (
      unique: 0,
      partial: 0,
      columns: 'device_id',
      where: null,
    ),
  },
  'group_pending_messages': {
    'group_pending_by_sender': (
      unique: 0,
      partial: 0,
      columns: 'group_id,sender_device_id,seq',
      where: null,
    ),
  },
  'messages': {
    'messages_conversation': (
      unique: 0,
      partial: 0,
      columns: 'conversation_id,seq',
      where: null,
    ),
    'messages_unread': (
      unique: 0,
      partial: 1,
      columns: 'conversation_id',
      where:
          "outgoing = 0 AND read_at IS NULL AND status IN ('received', 'undecryptable', 'unsupported')",
    ),
  },
};

const Map<String, List<_AutoIndex>> _v10AutoIndexes = {
  'attachments': [
    (unique: 1, origin: 'pk', columns: 'message_id'),
  ],
  'blocked_users': [
    (unique: 1, origin: 'pk', columns: 'user_id'),
  ],
  'contact_devices': [
    (unique: 1, origin: 'pk', columns: 'user_id,device_id'),
  ],
  'contacts': [
    (unique: 1, origin: 'pk', columns: 'user_id'),
  ],
  'conversations': [
    (unique: 1, origin: 'pk', columns: 'id'),
  ],
  'deferred_envelopes': [
    (unique: 1, origin: 'pk', columns: 'envelope_id'),
    (unique: 1, origin: 'u', columns: 'message_id'),
  ],
  'device_owners': [
    (unique: 1, origin: 'pk', columns: 'device_id'),
  ],
  'group_invites': [
    (unique: 1, origin: 'pk', columns: 'invite_id'),
  ],
  'group_member_devices': [
    (unique: 1, origin: 'pk', columns: 'group_id,user_id,device_id'),
  ],
  'group_members': [
    (unique: 1, origin: 'pk', columns: 'group_id,user_id'),
  ],
  'group_owner_history': [
    (unique: 1, origin: 'pk', columns: 'group_id,from_version'),
  ],
  'group_pending_messages': [
    (unique: 1, origin: 'u', columns: 'envelope_id'),
  ],
  'group_remote_sender_keys': [
    (
      unique: 1,
      origin: 'pk',
      columns: 'group_id,sender_user_id,sender_device_id,distribution_id',
    ),
  ],
  'group_skdm_sent': [
    (
      unique: 1,
      origin: 'pk',
      columns: 'group_id,distribution_id,recipient_device_id',
    ),
  ],
  'groups': [
    (unique: 1, origin: 'pk', columns: 'group_id'),
  ],
  'identities': [
    (unique: 1, origin: 'pk', columns: 'address'),
  ],
  'kv': [
    (unique: 1, origin: 'pk', columns: 'key'),
  ],
  'kyber_prekeys': [],
  'kyber_used_base_keys': [
    (unique: 1, origin: 'pk', columns: 'kyber_id,ec_prekey_id,base_key'),
  ],
  'messages': [
    (unique: 1, origin: 'u', columns: 'id'),
  ],
  'outbox': [
    (unique: 1, origin: 'pk', columns: 'client_message_id'),
  ],
  'pending_envelopes': [
    (unique: 1, origin: 'pk', columns: 'envelope_id'),
  ],
  'prekeys': [],
  'seen_envelopes': [
    (unique: 1, origin: 'pk', columns: 'envelope_id'),
  ],
  'sender_keys': [
    (unique: 1, origin: 'pk', columns: 'sender,distribution_id'),
  ],
  'sessions': [
    (unique: 1, origin: 'pk', columns: 'address'),
  ],
  'signed_prekeys': [],
  'sync_state': [
    (unique: 1, origin: 'pk', columns: 'key'),
  ],
};

const Map<String, _Trigger> _v10Triggers = {
  'contacts_verified_key_changed': (
    table: 'contacts',
    sql: 'CREATE TRIGGER contacts_verified_key_changed '
        'AFTER UPDATE OF verified_key ON contacts '
        'WHEN NEW.verified_key IS NOT OLD.verified_key '
        'BEGIN '
        'UPDATE contacts SET verified_at = NULL WHERE user_id = NEW.user_id; '
        'END',
  ),
};

String _normSql(String sql) => sql.replaceAll(RegExp(r'\s+'), ' ').trim();

String? _extractWhere(String? sql) {
  if (sql == null) return null;
  final m = RegExp(r'\bWHERE\s+(.+)$', caseSensitive: false).firstMatch(_normSql(sql));
  return m?.group(1)?.trim();
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('app_db_schema_test');
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  test('fresh v1 schema matches the reference v10 schema structurally', () async {
    final db = await AppDb.open(
      userId: 'u',
      secrets: MemoryStore(),
      opener: ffiOpener,
      directory: tmp.path,
    );
    addTearDown(db.close);
    final d = db.db;

    expect(AppDb.version, 1);
    expect(await d.getVersion(), 1);

    final master = await d.rawQuery(
      "SELECT type, name, tbl_name, sql FROM sqlite_master "
      "WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
    );

    // Tables.
    final actualTableNames = [
      for (final r in master)
        if (r['type'] == 'table') r['name'] as String,
    ];
    expect(actualTableNames, unorderedEquals(_v10Tables.keys));

    // Index SQL map for partial-index WHERE verification.
    final indexSqlByName = {
      for (final r in master)
        if (r['type'] == 'index') r['name'] as String: r['sql'] as String?,
    };

    for (final table in actualTableNames) {
      // Columns (order-independent).
      final colRows = await d.rawQuery('PRAGMA table_info($table)');
      final actualCols = <String, _Col>{
        for (final c in colRows)
          c['name'] as String: (
            type: c['type'] as String,
            notnull: c['notnull'] as int,
            dfltValue: c['dflt_value'] as String?,
            pk: c['pk'] as int,
          ),
      };
      expect(actualCols, _v10Tables[table], reason: 'columns of $table');

      // Indexes (explicit by name + autoindexes by origin/unique/columns).
      final idxList = await d.rawQuery('PRAGMA index_list($table)');
      final actualExplicit = <String, _ExplicitIndex>{};
      final actualAuto = <_AutoIndex>[];
      for (final idx in idxList) {
        final name = idx['name'] as String;
        final origin = idx['origin'] as String;
        final info = await d.rawQuery('PRAGMA index_info($name)');
        final cols = [for (final c in info) c['name'] as String].join(',');
        if (origin == 'c') {
          actualExplicit[name] = (
            unique: idx['unique'] as int,
            partial: idx['partial'] as int,
            columns: cols,
            where: _extractWhere(indexSqlByName[name]),
          );
        } else {
          actualAuto.add((
            unique: idx['unique'] as int,
            origin: origin,
            columns: cols,
          ));
        }
      }
      expect(
        actualExplicit,
        _v10ExplicitIndexes[table] ?? const <String, _ExplicitIndex>{},
        reason: 'explicit indexes of $table',
      );
      expect(
        actualAuto,
        unorderedEquals(_v10AutoIndexes[table] ?? const <_AutoIndex>[]),
        reason: 'autoindexes of $table',
      );
    }

    // Triggers.
    final actualTriggers = <String, _Trigger>{
      for (final r in master)
        if (r['type'] == 'trigger')
          r['name'] as String: (
            table: r['tbl_name'] as String,
            sql: _normSql(r['sql'] as String),
          ),
    };
    expect(actualTriggers, _v10Triggers);
  });

  test('contacts_verified_key_changed trigger clears verified_at only when verified_key changes',
      () async {
    final db = await AppDb.open(
      userId: 'u',
      secrets: MemoryStore(),
      opener: ffiOpener,
      directory: tmp.path,
    );
    addTearDown(db.close);
    final d = db.db;
    final repo = ChatRepository(d);
    addTearDown(repo.dispose);

    final k1 = Uint8List.fromList(List.filled(33, 1));
    final k2 = Uint8List.fromList(List.filled(33, 2));
    await d.insert('contacts', {
      'user_id': 'bob',
      'display_name': 'Bob',
      'device_id': 'dev-bob',
      'identity_key': k1,
      'verified_key': k1,
      'verified_at': 12345,
      'since': '2026-12-01T00:00:00Z',
    });
    expect((await repo.contact('bob'))!.isVerified, isTrue);

    // Updating an unrelated column preserves verified_at.
    await d.update('contacts', {'display_name': 'Robert'},
        where: 'user_id = ?', whereArgs: ['bob']);
    expect((await repo.contact('bob'))!.isVerified, isTrue);

    // Updating verified_key to the same bytes preserves verified_at.
    await d.update('contacts', {'verified_key': Uint8List.fromList(k1)},
        where: 'user_id = ?', whereArgs: ['bob']);
    expect((await repo.contact('bob'))!.isVerified, isTrue);

    // Changing verified_key clears verified_at.
    await d.update('contacts', {'verified_key': k2},
        where: 'user_id = ?', whereArgs: ['bob']);
    expect((await repo.contact('bob'))!.isVerified, isFalse);
  });

  test('default column values and messages_unread partial index behavior',
      () async {
    final db = await AppDb.open(
      userId: 'u',
      secrets: MemoryStore(),
      opener: ffiOpener,
      directory: tmp.path,
    );
    addTearDown(db.close);
    final d = db.db;

    await d.insert('contacts', {
      'user_id': 'bob',
      'display_name': 'Bob',
      'since': '2026-12-01T00:00:00Z',
    });
    expect((await d.query('contacts')).single['rejected_held'], 0);

    await d.insert('conversations', {
      'id': 'direct:bob',
      'kind': 'direct',
      'peer_user_id': 'bob',
      'created_at': 1,
    });
    expect((await d.query('conversations')).single['unread_count'], 0);

    await d.insert('messages', {
      'id': 'm-1',
      'conversation_id': 'direct:bob',
      'outgoing': 0,
      'body': 'hi',
      'sent_at': 1,
      'status': 'received',
    });
    expect((await d.query('messages')).single['undelivered_count'], 0);

    await d.insert('groups', {
      'group_id': 'g-1',
      'owner_id': 'bob',
    });
    final g = (await d.query('groups')).single;
    expect(g['name'], '');
    expect(g['name_version'], 0);
    expect(g['version'], 0);
    expect(g['closed'], 0);

    await d.insert('group_members', {
      'group_id': 'g-1',
      'user_id': 'bob',
      'role': 'owner',
    });
    final gm = (await d.query('group_members')).single;
    expect(gm['display_name'], '');
    expect(gm['joined_version'], 0);
    expect(gm['rejected_devices'], 0);

    // Unread query uses the partial index messages_unread.
    final plan = await d.rawQuery(
      'EXPLAIN QUERY PLAN SELECT COUNT(*) FROM messages '
      'WHERE conversation_id = ? AND outgoing = 0 AND read_at IS NULL '
      'AND status IN ${AppDb.unreadStatuses}',
      ['direct:bob'],
    );
    expect(
      plan.map((r) => r['detail'] as String).join(' '),
      contains('messages_unread'),
    );
  });

  group('unsupported database versions', () {
    for (final oldVersion in [2, 10, 11]) {
      test('rejects user_version = $oldVersion without modifying the file',
          () async {
        final kv = MemoryStore();
        final dbPath = '${tmp.path}/messenger_u.db';

        // Create a database with the foreign user_version and a marker row.
        final seed = await ffiOpener(
          dbPath,
          'ignored',
          version: oldVersion,
          onCreate: (db, _) async {
            await db.execute(
                'CREATE TABLE marker (id INTEGER PRIMARY KEY, val TEXT)');
            await db.insert('marker', {'id': 1, 'val': 'keep-me'});
          },
        );
        await seed.close();

        final file = File(dbPath);
        final beforeBytes = await file.readAsBytes();
        expect(beforeBytes, isNotEmpty);

        await expectLater(
          () => AppDb.open(
            userId: 'u',
            secrets: kv,
            opener: ffiOpener,
            directory: tmp.path,
          ),
          throwsA(
            isA<UnsupportedDbVersion>()
                .having((e) => e.found, 'found', oldVersion)
                .having((e) => e.expected, 'expected', AppDb.version)
                .having(
                  (e) => e.toString(),
                  'toString',
                  contains('delete the database or reinstall the app'),
                ),
          ),
        );

        expect(await file.exists(), isTrue);
        expect(await file.readAsBytes(), beforeBytes);
      });
    }

    test('rejects onUpgrade path too without modifying the file', () async {
      final kv = MemoryStore();
      final dbPath = '${tmp.path}/messenger_u.db';

      // Create a database and set user_version = -1 so sqflite invokes onUpgrade
      // (oldVersion = -1 < newVersion = 1, oldVersion != 0).
      final seed = await ffiOpener(
        dbPath,
        'ignored',
        version: 1,
        onCreate: (db, _) async {
          await db.execute('CREATE TABLE marker (id INTEGER PRIMARY KEY)');
        },
      );
      await seed.execute('PRAGMA user_version = -1');
      await seed.close();

      final file = File(dbPath);
      final beforeBytes = await file.readAsBytes();

      await expectLater(
        () => AppDb.open(
          userId: 'u',
          secrets: kv,
          opener: ffiOpener,
          directory: tmp.path,
        ),
        throwsA(
          isA<UnsupportedDbVersion>()
              .having((e) => e.found, 'found', -1)
              .having((e) => e.expected, 'expected', AppDb.version),
        ),
      );

      expect(await file.exists(), isTrue);
      expect(await file.readAsBytes(), beforeBytes);
    });
  });
}
