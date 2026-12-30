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

/// Frozen reference schema snapshot for version 1.
///
/// Do not update this snapshot to match an in-place edit of v1: version 1 is
/// frozen so existing user databases can be migrated without losing chats.
/// Add a new [DbMigrationStep] in `AppDb.migrations` and bump `AppDb.version`.
const Map<String, Map<String, _Col>> _v1Tables = {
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

const Map<String, Map<String, _ExplicitIndex>> _v1ExplicitIndexes = {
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

const Map<String, List<_AutoIndex>> _v1AutoIndexes = {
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

const Map<String, _Trigger> _v1Triggers = {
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

typedef _SchemaSnapshot = ({
  Map<String, Map<String, _Col>> tables,
  Map<String, Map<String, _ExplicitIndex>> explicitIndexes,
  Map<String, List<_AutoIndex>> autoIndexes,
  Map<String, _Trigger> triggers,
});

const _frozenV1Reason =
    'Schema v1 is frozen and must not be modified in place; add a new '
    'migration step in AppDb.migrations and bump AppDb.version instead.';

String _normSql(String sql) => sql.replaceAll(RegExp(r'\s+'), ' ').trim();

String? _extractWhere(String? sql) {
  if (sql == null) return null;
  final m = RegExp(r'\bWHERE\s+(.+)$', caseSensitive: false).firstMatch(_normSql(sql));
  return m?.group(1)?.trim();
}

Future<_SchemaSnapshot> _readSchema(Database d) async {
  final master = await d.rawQuery(
    "SELECT type, name, tbl_name, sql FROM sqlite_master "
    "WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
  );

  final tableNames = [
    for (final r in master)
      if (r['type'] == 'table') r['name'] as String,
  ];
  final indexSqlByName = {
    for (final r in master)
      if (r['type'] == 'index') r['name'] as String: r['sql'] as String?,
  };

  final tables = <String, Map<String, _Col>>{};
  final explicitIndexes = <String, Map<String, _ExplicitIndex>>{};
  final autoIndexes = <String, List<_AutoIndex>>{};

  for (final table in tableNames) {
    final colRows = await d.rawQuery('PRAGMA table_info($table)');
    tables[table] = {
      for (final c in colRows)
        c['name'] as String: (
          type: c['type'] as String,
          notnull: c['notnull'] as int,
          dfltValue: c['dflt_value'] as String?,
          pk: c['pk'] as int,
        ),
    };

    final idxList = await d.rawQuery('PRAGMA index_list($table)');
    final explicit = <String, _ExplicitIndex>{};
    final auto = <_AutoIndex>[];
    for (final idx in idxList) {
      final name = idx['name'] as String;
      final origin = idx['origin'] as String;
      final info = await d.rawQuery('PRAGMA index_info($name)');
      final cols = [for (final c in info) c['name'] as String].join(',');
      if (origin == 'c') {
        explicit[name] = (
          unique: idx['unique'] as int,
          partial: idx['partial'] as int,
          columns: cols,
          where: _extractWhere(indexSqlByName[name]),
        );
      } else {
        auto.add((
          unique: idx['unique'] as int,
          origin: origin,
          columns: cols,
        ));
      }
    }
    if (explicit.isNotEmpty) explicitIndexes[table] = explicit;
    autoIndexes[table] = auto;
  }

  final triggers = <String, _Trigger>{
    for (final r in master)
      if (r['type'] == 'trigger')
        r['name'] as String: (
          table: r['tbl_name'] as String,
          sql: _normSql(r['sql'] as String),
        ),
  };

  return (
    tables: tables,
    explicitIndexes: explicitIndexes,
    autoIndexes: autoIndexes,
    triggers: triggers,
  );
}

void _expectSchemasEqual(_SchemaSnapshot actual, _SchemaSnapshot expected,
    {String? reason}) {
  final suffix = reason == null ? '' : ' — $reason';
  expect(
    actual.tables.keys,
    unorderedEquals(expected.tables.keys),
    reason: 'table list$suffix',
  );
  for (final table in actual.tables.keys) {
    expect(
      actual.tables[table],
      expected.tables[table],
      reason: 'columns of $table$suffix',
    );
    expect(
      actual.explicitIndexes[table] ?? const <String, _ExplicitIndex>{},
      expected.explicitIndexes[table] ?? const <String, _ExplicitIndex>{},
      reason: 'explicit indexes of $table$suffix',
    );
    expect(
      actual.autoIndexes[table] ?? const <_AutoIndex>[],
      unorderedEquals(expected.autoIndexes[table] ?? const <_AutoIndex>[]),
      reason: 'autoindexes of $table$suffix',
    );
  }
  expect(actual.triggers, expected.triggers, reason: 'triggers$suffix');
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('app_db_schema_test');
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  test('frozen v1 schema matches the reference snapshot', () async {
    final db = await AppDb.open(
      userId: 'u',
      secrets: MemoryStore(),
      opener: ffiOpener,
      directory: tmp.path,
      schemaVersion: 1,
      migrationSteps: const [],
    );
    addTearDown(db.close);
    final d = db.db;

    expect(await d.getVersion(), 1);
    final actual = await _readSchema(d);
    const expected = (
      tables: _v1Tables,
      explicitIndexes: _v1ExplicitIndexes,
      autoIndexes: _v1AutoIndexes,
      triggers: _v1Triggers,
    );
    _expectSchemasEqual(actual, expected, reason: _frozenV1Reason);
  });

  test('production AppDb.version and AppDb.migrations are valid', () {
    expect(
      () => AppDb.validateMigrations(AppDb.version, AppDb.migrations),
      returnsNormally,
    );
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
                  (e) => e.toString().toLowerCase(),
                  'toString',
                  allOf(
                    contains('update the app'),
                    isNot(contains('delete the database')),
                    isNot(contains('reinstall')),
                  ),
                ),
          ),
        );

        expect(await file.exists(), isTrue);
        expect(await file.readAsBytes(), beforeBytes);
      });
    }

    test('rejects invalid negative user_version without modifying the file',
        () async {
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
          isA<DbMigrationFailed>()
              .having((e) => e.fromVersion, 'fromVersion', -1)
              .having((e) => e.toVersion, 'toVersion', AppDb.version),
        ),
      );

      expect(await file.exists(), isTrue);
      expect(await file.readAsBytes(), beforeBytes);
    });
  });

  group('migrations', () {
    List<DbMigrationStep> sampleSteps(List<int> ran) => [
          DbMigrationStep(2, (db) async {
            ran.add(2);
            await db.execute(
                'ALTER TABLE contacts ADD COLUMN nickname TEXT');
            await db.execute(
                'CREATE INDEX contacts_nickname ON contacts (nickname)');
          }),
          DbMigrationStep(3, (db) async {
            ran.add(3);
            await db.execute('''CREATE TABLE message_reactions (
              message_id TEXT NOT NULL,
              sender_user_id TEXT NOT NULL,
              emoji TEXT NOT NULL,
              PRIMARY KEY (message_id, sender_user_id)
            )''');
          }),
        ];

    Future<void> seedAllMainTables(Database d) async {
      final key = Uint8List.fromList(List.generate(33, (i) => i + 1));
      final blob = Uint8List.fromList([1, 2, 3, 4]);

      await d.insert('contacts', {
        'user_id': 'bob',
        'display_name': 'Bob',
        'device_id': 'dev-bob',
        'identity_key': key,
        'verified_key': key,
        'since': '2026-12-01T00:00:00Z',
      });
      await d.insert('conversations', {
        'id': 'direct:bob',
        'kind': 'direct',
        'peer_user_id': 'bob',
        'last_message_id': 'm-1',
        'last_activity': 1000,
        'unread_count': 1,
        'created_at': 1000,
      });
      await d.insert('messages', {
        'id': 'm-1',
        'conversation_id': 'direct:bob',
        'sender_user_id': 'bob',
        'outgoing': 0,
        'body': 'hello v1',
        'sent_at': 1000,
        'status': 'received',
      });
      await d.insert('groups', {
        'group_id': 'g-1',
        'name': 'Team',
        'owner_id': 'bob',
      });
      await d.insert('group_members', {
        'group_id': 'g-1',
        'user_id': 'bob',
        'display_name': 'Bob',
        'role': 'owner',
      });
      await d.insert('attachments', {
        'message_id': 'm-1',
        'conversation_id': 'direct:bob',
        'outgoing': 0,
        'key': Uint8List.fromList(List.filled(32, 7)),
        'digest': Uint8List.fromList(List.filled(32, 8)),
        'size': 128,
        'padded_size': 256,
        'ciphertext_size': 284,
        'name': 'photo.jpg',
        'mime': 'image/jpeg',
        'kind': 'image',
        'transfer_state': 'ready',
        'created_at': 1000,
      });
      await d.insert('kv', {
        'key': 'device_id',
        'value': Uint8List.fromList('dev-self'.codeUnits),
      });
      await d.insert('sessions', {
        'address': 'dev-bob.1',
        'record': blob,
      });
      await d.insert('identities', {
        'address': 'dev-bob.1',
        'key': key,
      });
      await d.insert('outbox', {
        'client_message_id': 'cm-1',
        'message_id': 'm-2',
        'peer': 'bob',
        'device_id': 'dev-bob',
        'ciphertext': blob,
        'created_at': 1001,
      });
    }

    Future<void> expectAllMainTablesIntact(Database d) async {
      expect((await d.query('contacts')).single['display_name'], 'Bob');
      expect((await d.query('conversations')).single['id'], 'direct:bob');
      expect((await d.query('messages')).single['body'], 'hello v1');
      expect((await d.query('groups')).single['name'], 'Team');
      expect((await d.query('group_members')).single['user_id'], 'bob');
      expect((await d.query('attachments')).single['name'], 'photo.jpg');
      expect(
        String.fromCharCodes(
            (await d.query('kv', where: "key = 'device_id'")).single['value']
                as Uint8List),
        'dev-self',
      );
      expect((await d.query('sessions')).single['address'], 'dev-bob.1');
      expect((await d.query('identities')).single['address'], 'dev-bob.1');
      expect((await d.query('outbox')).single['client_message_id'], 'cm-1');
    }

    test(
        'migrates populated v1 database through steps 2..3 in order once, '
        'preserving all data, and reopening runs nothing', () async {
      final kv = MemoryStore();

      final v1 = await AppDb.open(
        userId: 'u',
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
        schemaVersion: 1,
        migrationSteps: const [],
      );
      await seedAllMainTables(v1.db);
      await v1.close();

      final ran = <int>[];
      final v3 = await AppDb.open(
        userId: 'u',
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
        schemaVersion: 3,
        migrationSteps: sampleSteps(ran),
      );
      expect(ran, [2, 3]);
      expect(await v3.db.getVersion(), 3);
      await expectAllMainTablesIntact(v3.db);
      await v3.close();

      // Reopening at v3 must not run any migration step again.
      final ranAgain = <int>[];
      final reopened = await AppDb.open(
        userId: 'u',
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
        schemaVersion: 3,
        migrationSteps: sampleSteps(ranAgain),
      );
      addTearDown(reopened.close);
      expect(ranAgain, isEmpty);
      expect(await reopened.db.getVersion(), 3);
      await expectAllMainTablesIntact(reopened.db);
    });

    test('incremental v1 -> v2 -> v3 upgrade skips already-applied steps',
        () async {
      final kv = MemoryStore();

      final v1 = await AppDb.open(
        userId: 'u',
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
        schemaVersion: 1,
        migrationSteps: const [],
      );
      await seedAllMainTables(v1.db);
      await v1.close();

      final ranTo2 = <int>[];
      final v2 = await AppDb.open(
        userId: 'u',
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
        schemaVersion: 2,
        migrationSteps: [sampleSteps(ranTo2).first],
      );
      expect(ranTo2, [2]);
      expect(await v2.db.getVersion(), 2);
      await v2.close();

      final ranTo3 = <int>[];
      final v3 = await AppDb.open(
        userId: 'u',
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
        schemaVersion: 3,
        migrationSteps: sampleSteps(ranTo3),
      );
      addTearDown(v3.close);
      expect(ranTo3, [3]);
      expect(await v3.db.getVersion(), 3);
      await expectAllMainTablesIntact(v3.db);
    });

    test('fresh v3 database and v1->v3 upgraded database have identical schema',
        () async {
      final freshDir = await tmp.createTemp('fresh_');
      final upgradedDir = await tmp.createTemp('upgraded_');

      final freshRan = <int>[];
      final fresh = await AppDb.open(
        userId: 'u',
        secrets: MemoryStore(),
        opener: ffiOpener,
        directory: freshDir.path,
        schemaVersion: 3,
        migrationSteps: sampleSteps(freshRan),
      );
      addTearDown(fresh.close);
      expect(freshRan, [2, 3]);

      final upgradedKv = MemoryStore();
      final v1 = await AppDb.open(
        userId: 'u',
        secrets: upgradedKv,
        opener: ffiOpener,
        directory: upgradedDir.path,
        schemaVersion: 1,
        migrationSteps: const [],
      );
      await v1.close();

      final upgradedRan = <int>[];
      final upgraded = await AppDb.open(
        userId: 'u',
        secrets: upgradedKv,
        opener: ffiOpener,
        directory: upgradedDir.path,
        schemaVersion: 3,
        migrationSteps: sampleSteps(upgradedRan),
      );
      addTearDown(upgraded.close);
      expect(upgradedRan, [2, 3]);

      final freshSchema = await _readSchema(fresh.db);
      final upgradedSchema = await _readSchema(upgraded.db);
      _expectSchemasEqual(
        freshSchema,
        upgradedSchema,
        reason: 'fresh v3 vs upgraded v1->v3',
      );
    });

    test(
        'failed step rolls back earlier steps and version, preserves data and '
        'key, and a retry with fixed step succeeds', () async {
      final kv = MemoryStore();

      final v1 = await AppDb.open(
        userId: 'u',
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
        schemaVersion: 1,
        migrationSteps: const [],
      );
      await seedAllMainTables(v1.db);
      await v1.close();

      final savedKey = await kv.read('db.key.u');
      expect(savedKey, isNotNull);

      final failingSteps = [
        DbMigrationStep(2, (db) async {
          await db.execute('ALTER TABLE contacts ADD COLUMN nickname TEXT');
          await db.update('contacts', {'nickname': 'Bobby'},
              where: 'user_id = ?', whereArgs: ['bob']);
        }),
        DbMigrationStep(3, (db) async {
          throw StateError('simulated migration failure at step 3');
        }),
      ];

      await expectLater(
        () => AppDb.open(
          userId: 'u',
          secrets: kv,
          opener: ffiOpener,
          directory: tmp.path,
          schemaVersion: 3,
          migrationSteps: failingSteps,
        ),
        throwsA(
          isA<DbMigrationFailed>()
              .having((e) => e.fromVersion, 'fromVersion', 1)
              .having((e) => e.toVersion, 'toVersion', 3)
              .having((e) => e.failedVersion, 'failedVersion', 3),
        ),
      );

      // File and key must not be deleted.
      expect(await File('${tmp.path}/messenger_u.db').exists(), isTrue);
      expect(await kv.read('db.key.u'), savedKey);

      // Reopen at v1: version is still 1, data intact, step 2 was rolled back.
      final afterFail = await AppDb.open(
        userId: 'u',
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
        schemaVersion: 1,
        migrationSteps: const [],
      );
      expect(await afterFail.db.getVersion(), 1);
      await expectAllMainTablesIntact(afterFail.db);
      final contactCols =
          await afterFail.db.rawQuery('PRAGMA table_info(contacts)');
      expect(
        contactCols.map((c) => c['name']),
        isNot(contains('nickname')),
      );
      await afterFail.close();

      // Next launch with fixed steps succeeds.
      final ran = <int>[];
      final fixed = await AppDb.open(
        userId: 'u',
        secrets: kv,
        opener: ffiOpener,
        directory: tmp.path,
        schemaVersion: 3,
        migrationSteps: sampleSteps(ran),
      );
      addTearDown(fixed.close);
      expect(ran, [2, 3]);
      expect(await fixed.db.getVersion(), 3);
      await expectAllMainTablesIntact(fixed.db);
      final fixedCols = await fixed.db.rawQuery('PRAGMA table_info(contacts)');
      expect(fixedCols.map((c) => c['name']), contains('nickname'));
    });

    test('validation catches gaps, duplicates, out-of-order, and bad versions',
        () {
      Future<void> noop(Database db) async {}

      // Gap: missing step 2.
      expect(
        () => AppDb.validateMigrations(3, [DbMigrationStep(3, noop)]),
        throwsA(isA<ArgumentError>()
            .having((e) => e.toString(), 'msg', contains('Missing'))),
      );

      // Gap: missing step 3.
      expect(
        () => AppDb.validateMigrations(
            4, [DbMigrationStep(2, noop), DbMigrationStep(4, noop)]),
        throwsA(isA<ArgumentError>()
            .having((e) => e.toString(), 'msg', contains('Missing'))),
      );

      // Duplicate version.
      expect(
        () => AppDb.validateMigrations(
            2, [DbMigrationStep(2, noop), DbMigrationStep(2, noop)]),
        throwsA(isA<ArgumentError>()
            .having((e) => e.toString(), 'msg', contains('Duplicate'))),
      );

      // Out-of-order steps.
      expect(
        () => AppDb.validateMigrations(
            3, [DbMigrationStep(3, noop), DbMigrationStep(2, noop)]),
        throwsA(isA<ArgumentError>()
            .having((e) => e.toString(), 'msg', contains('ascending'))),
      );

      // Step version <= 1.
      expect(
        () => AppDb.validateMigrations(2, [DbMigrationStep(1, noop)]),
        throwsA(isA<ArgumentError>()),
      );

      // Step version > targetVersion.
      expect(
        () => AppDb.validateMigrations(
            2, [DbMigrationStep(2, noop), DbMigrationStep(3, noop)]),
        throwsA(isA<ArgumentError>()),
      );

      // targetVersion < 1.
      expect(
        () => AppDb.validateMigrations(0, const []),
        throwsA(isA<ArgumentError>()),
      );
    });
  });
}
