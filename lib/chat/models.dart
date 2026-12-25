import 'dart:convert';
import 'dart:typed_data';

import 'attachments/filename_sanitizer.dart';

enum MessageStatus {
  /// Outgoing attachment being encrypted or uploaded before the envelope is
  /// encrypted and queued into the outbox.
  uploading,

  /// Encrypted and waiting in the outbox to reach the server.
  pending,

  /// The server accepted it ("принято сервером").
  sent,

  /// The recipient opened the chat and sent an E2EE read receipt.
  read,

  /// The server refused it for good (e.g. too large, not a contact).
  failed,

  /// Held until the user acts: the contact's security key changed or the
  /// server reported a device that is recorded for someone else (confirm in
  /// the chat), or older held messages of the chat wait for "send again".
  /// Never sent automatically.
  blocked,

  /// Outgoing, held because the contact had no usable device (no device
  /// known, none returned by the server, or the server refused the device
  /// set) while their key did not change. Re-queued in order, before newer
  /// messages, after the contact is re-read (next message, incoming messages,
  /// back on screen) or with "send again".
  unreachable,

  received,

  /// An envelope arrived but could not be decrypted.
  undecryptable,

  /// Decrypted payload has an unknown type or unsupported schema version;
  /// `body` stores the raw decrypted JSON string.
  unsupported,

  /// Outgoing, not encrypted yet: the contact's device published no
  /// post-quantum (Kyber) prekey, so no PQXDH session can be started.
  /// Retried with the next message to this contact.
  noPqKeys,

  /// Local system notice in chat history (e.g. "You joined the group").
  system,

  /// Incoming, not opened yet: the envelope came under a key the user has
  /// not confirmed and is kept (`deferred_envelopes`) until they confirm or
  /// reject it. The row only holds the message's place in the local order
  /// ([ChatMessage.seq]); it is never shown or counted (the chat shows one
  /// line for all of them, [ChatSummary.deferredCount]).
  deferred,
}

enum GroupRole { owner, member }

class GroupInfo {
  const GroupInfo({
    required this.groupId,
    required this.name,
    this.nameVersion = 0,
    required this.version,
    required this.ownerId,
    required this.closed,
    this.myRole,
    this.myJoinedVersion,
    this.stateCursor,
    this.myDistributionId,
  });

  factory GroupInfo.fromRow(Map<String, Object?> r) => GroupInfo(
        groupId: r['group_id'] as String,
        name: r['name'] as String? ?? '',
        nameVersion: r['name_version'] as int? ?? 0,
        version: r['version'] as int? ?? 0,
        ownerId: r['owner_id'] as String,
        closed: (r['closed'] as int? ?? 0) != 0,
        myRole: r['my_role'] is String
            ? GroupRole.values.byName(r['my_role'] as String)
            : null,
        myJoinedVersion: r['my_joined_version'] as int?,
        stateCursor: r['state_cursor'] as String?,
        myDistributionId: r['my_distribution_id'] as String?,
      );

  final String groupId;
  final String name;
  final int nameVersion;
  final int version;
  final String ownerId;
  final bool closed;
  final GroupRole? myRole;
  final int? myJoinedVersion;
  final String? stateCursor;
  final String? myDistributionId;

  bool get isActiveMember => !closed && myRole != null;
  bool get isOwner => !closed && myRole == GroupRole.owner;
}

class GroupMember {
  const GroupMember({
    required this.groupId,
    required this.userId,
    required this.displayName,
    required this.role,
    required this.joinedVersion,
    this.rejectedDevices = 0,
  });

  factory GroupMember.fromRow(Map<String, Object?> r) => GroupMember(
        groupId: r['group_id'] as String,
        userId: r['user_id'] as String,
        displayName: r['display_name'] as String? ?? '',
        role: GroupRole.values.byName(r['role'] as String),
        joinedVersion: r['joined_version'] as int? ?? 0,
        rejectedDevices: r['rejected_devices'] as int? ?? 0,
      );

  final String groupId;
  final String userId;
  final String displayName;
  final GroupRole role;
  final int joinedVersion;

  /// Devices the server listed for this member in the latest snapshot that
  /// this client refused (recorded for another person, listed twice, or a
  /// key other than the one stored for the device). Such a member gets no
  /// sender key from this device for them; the group screen warns.
  final int rejectedDevices;

  bool get hasDeviceProblem => rejectedDevices > 0;
}

class GroupMemberDevice {
  const GroupMemberDevice({
    required this.groupId,
    required this.userId,
    required this.deviceId,
    this.identityKey,
  });

  factory GroupMemberDevice.fromRow(Map<String, Object?> r) =>
      GroupMemberDevice(
        groupId: r['group_id'] as String,
        userId: r['user_id'] as String,
        deviceId: r['device_id'] as String,
        identityKey: r['identity_key'] as Uint8List?,
      );

  final String groupId;
  final String userId;
  final String deviceId;
  final Uint8List? identityKey;
}

class GroupInviteInfo {
  const GroupInviteInfo({
    required this.inviteId,
    required this.groupId,
    required this.inviterId,
    required this.inviterName,
    this.groupName,
    required this.status,
    required this.createdAt,
  });

  factory GroupInviteInfo.fromRow(Map<String, Object?> r) => GroupInviteInfo(
        inviteId: r['invite_id'] as String,
        groupId: r['group_id'] as String,
        inviterId: r['inviter_id'] as String,
        inviterName: r['inviter_name'] as String,
        groupName: r['group_name'] as String?,
        status: r['status'] as String,
        createdAt: DateTime.parse(r['created_at'] as String),
      );

  final String inviteId;
  final String groupId;
  final String inviterId;
  final String inviterName;
  final String? groupName;
  final String status;
  final DateTime createdAt;
}

class PendingGroupMessage {
  const PendingGroupMessage({
    required this.seq,
    required this.envelopeId,
    required this.groupId,
    required this.groupVersion,
    required this.senderUserId,
    required this.senderDeviceId,
    required this.messageId,
    required this.version,
    required this.ciphertext,
    required this.acceptedAt,
  });

  factory PendingGroupMessage.fromRow(Map<String, Object?> r) =>
      PendingGroupMessage(
        seq: r['seq'] as int,
        envelopeId: r['envelope_id'] as String,
        groupId: r['group_id'] as String,
        groupVersion: r['group_version'] as int,
        senderUserId: r['sender_user_id'] as String,
        senderDeviceId: r['sender_device_id'] as String,
        messageId: r['message_id'] as String,
        version: r['version'] as int,
        ciphertext: r['ciphertext'] as Uint8List,
        acceptedAt: DateTime.parse(r['accepted_at'] as String),
      );

  final int seq;
  final String envelopeId;
  final String groupId;
  final int groupVersion;
  final String senderUserId;
  final String senderDeviceId;
  final String messageId;
  final int version;
  final Uint8List ciphertext;
  final DateTime acceptedAt;
}

/// An envelope kept under a key the user has not confirmed
/// (`deferred_envelopes`), with the place its placeholder message holds.
class DeferredEnvelope {
  const DeferredEnvelope({
    required this.envelopeId,
    required this.userId,
    required this.deviceId,
    required this.identityKey,
    required this.messageId,
    required this.envelope,
    required this.seq,
    this.receivedWhileBlocked = false,
  });

  factory DeferredEnvelope.fromRow(Map<String, Object?> r) => DeferredEnvelope(
        envelopeId: r['envelope_id'] as String,
        userId: r['user_id'] as String,
        deviceId: r['device_id'] as String,
        identityKey: r['identity_key'] as Uint8List,
        messageId: r['message_id'] as String,
        envelope: (jsonDecode(r['raw_json'] as String) as Map)
            .cast<String, dynamic>(),
        seq: r['seq'] as int,
        receivedWhileBlocked: (r['received_while_blocked'] as int? ?? 0) != 0,
      );

  final String envelopeId;
  final String userId;
  final String deviceId;

  /// The key the envelope came under (presented in a PreKey message, or of
  /// the session it used).
  final Uint8List identityKey;

  /// The placeholder message ([MessageStatus.deferred]).
  final String messageId;

  /// The record as `/v1/inbox` returned it.
  final Map<String, dynamic> envelope;
  final int seq;

  /// Whether the sender was blocked when this envelope was stored. Never
  /// cleared on unblock: if opened after key confirmation, SKDMs are processed
  /// while visible content (text, files, etc.) and undecryptable notices are
  /// dropped without a trace.
  final bool receivedWhileBlocked;

  /// Whether it came under the device and key the user rejected for [c].
  bool underRejected(Contact c) =>
      c.rejectedDeviceId == deviceId &&
      c.rejectedKey != null &&
      bytesEqual(c.rejectedKey!, identityKey);

  /// Whether it can be opened now that [c] is as it is: it came from [c]'s
  /// device under the key the user trusts.
  bool opensFor(Contact c) =>
      c.deviceId == deviceId &&
      c.verifiedKey != null &&
      bytesEqual(c.verifiedKey!, identityKey);
}

class Contact {
  const Contact({
    required this.userId,
    required this.displayName,
    required this.deviceId,
    required this.identityKey,
    required this.verifiedKey,
    this.conflictDeviceId,
    this.conflictIdentityKey,
    this.conflictKind,
    this.rejectedDeviceId,
    this.rejectedKey,
    this.rejectedHeld = false,
    this.verifiedAt,
    this.deletedAt,
  });

  /// Every `contacts` column [Contact.fromRow] reads. A query that builds a
  /// contact for the UI selects exactly these (see `ChatRepository`), so the
  /// trust state ([sameTrustState], [pendingKey], [keyRejected]) is the same
  /// whichever query the contact came from.
  static const columns = [
    'user_id',
    'display_name',
    'device_id',
    'identity_key',
    'verified_key',
    'conflict_device_id',
    'conflict_identity_key',
    'conflict_kind',
    'rejected_device_id',
    'rejected_key',
    'rejected_held',
    'verified_at',
    'deleted_at',
  ];

  /// [r] must hold every one of [columns] (checked in debug builds and
  /// tests: a missing trust column would silently read as "nothing pending").
  factory Contact.fromRow(Map<String, Object?> r) {
    assert(columns.every(r.containsKey),
        'contact row without ${columns.where((c) => !r.containsKey(c))}');
    return Contact._fromRow(r);
  }

  factory Contact._fromRow(Map<String, Object?> r) => Contact(
        userId: r['user_id'] as String,
        displayName: r['display_name'] as String,
        deviceId: r['device_id'] as String?,
        identityKey: r['identity_key'] as Uint8List?,
        verifiedKey: r['verified_key'] as Uint8List?,
        conflictDeviceId: r['conflict_device_id'] as String?,
        conflictIdentityKey: r['conflict_identity_key'] as Uint8List?,
        conflictKind: r['conflict_kind'] as String?,
        rejectedDeviceId: r['rejected_device_id'] as String?,
        rejectedKey: r['rejected_key'] as Uint8List?,
        rejectedHeld: (r['rejected_held'] as int) != 0,
        verifiedAt: _time(r['verified_at']),
        deletedAt: _time(r['deleted_at']),
      );

  /// `contacts.conflict_kind`: the conflicting device is recorded for
  /// another person.
  static const conflictOther = 'other_user';

  /// `contacts.conflict_kind`: the contact has no trusted key yet and the
  /// server reported one more device for them (not trusted on first use
  /// after an earlier conflict).
  static const conflictUnverified = 'unverified';

  /// `contacts.conflict_kind`: envelopes came from another device of the
  /// contact under the key the user already trusts (a device change the
  /// server did not report, or a device the contact added).
  static const conflictSameKey = 'same_key';

  final String userId;
  final String displayName;
  final String? deviceId;
  final Uint8List? identityKey;
  final Uint8List? verifiedKey;

  /// A device (and its key) the server reported for this contact that this
  /// client has recorded as another person's: not used until the user
  /// confirms it in the chat ([deviceConflict]).
  final String? conflictDeviceId;
  final Uint8List? conflictIdentityKey;

  /// Why [deviceConflict] (`contacts.conflict_kind`): [conflictOther],
  /// [conflictUnverified] or [conflictSameKey]; null without a conflict.
  final String? conflictKind;

  /// The conflicting device is recorded for another person (also for a
  /// conflict of unknown kind: the strongest warning).
  bool get conflictOtherUser =>
      conflictKind != conflictUnverified && conflictKind != conflictSameKey;

  /// A device and key the user rejected ("Don't trust"): remembered, so
  /// neither the server reporting them nor the device presenting them asks
  /// again (or keeps envelopes for them), until the user verifies them or
  /// rejects another key.
  final String? rejectedDeviceId;
  final Uint8List? rejectedKey;

  /// The server reports the rejected device and key ([keyRejected]):
  /// sending is held until it reports the trusted key again or the user
  /// verifies the rejected one.
  final bool rejectedHeld;

  /// When the user verified [verifiedKey] (safety number compared); null if
  /// not verified. Cleared whenever [verifiedKey] changes.
  final DateTime? verifiedAt;

  /// When this contact's account was permanently deleted (null if active).
  final DateTime? deletedAt;

  /// Whether this contact permanently deleted their account.
  bool get isDeleted => deletedAt != null;

  /// The server reported a device for this contact that is recorded for
  /// someone else (or, without a trusted key, one more device). Sending is
  /// held until the user confirms the device.
  bool get deviceConflict => conflictDeviceId != null;

  /// The server reports a key for this contact that the user rejected.
  bool get keyRejected => rejectedKey != null && rejectedHeld;

  /// The user has to act before messages to this contact go out: a changed
  /// key, a conflicting device, or a key they rejected.
  bool get needsConfirmation =>
      !isDeleted && (keyChanged || deviceConflict || keyRejected);

  /// The user compared the safety number of the trusted key.
  bool get isVerified => verifiedAt != null;

  /// The key waiting for the user's decision (a conflicting device, a
  /// changed key, or a rejected one they may still verify), or null.
  Uint8List? get pendingKey => deviceConflict
      ? conflictIdentityKey
      : keyChanged
          ? identityKey
          : keyRejected
              ? rejectedKey
              : null;

  /// The key a safety number is shown for: the pending one if any, else the
  /// trusted one.
  Uint8List? get shownKey => pendingKey ?? verifiedKey ?? identityKey;

  /// Whether [other] is the same state of this contact as far as trust is
  /// concerned (devices, keys, conflict, rejection): a confirmation made on
  /// [other] applies to this one.
  bool sameTrustState(Contact other) {
    bool same(Uint8List? a, Uint8List? b) =>
        (a == null) == (b == null) && (a == null || bytesEqual(a, b!));
    return deviceId == other.deviceId &&
        same(identityKey, other.identityKey) &&
        same(verifiedKey, other.verifiedKey) &&
        conflictDeviceId == other.conflictDeviceId &&
        same(conflictIdentityKey, other.conflictIdentityKey) &&
        conflictKind == other.conflictKind &&
        rejectedDeviceId == other.rejectedDeviceId &&
        same(rejectedKey, other.rejectedKey) &&
        rejectedHeld == other.rejectedHeld &&
        isDeleted == other.isDeleted;
  }

  /// The contact's current key differs from the one the user trusted.
  bool get keyChanged =>
      identityKey != null &&
      verifiedKey != null &&
      !bytesEqual(identityKey!, verifiedKey!);
}

enum ConversationKind {
  /// 1:1 chat with one contact ([Conversation.peerUserId]).
  direct,

  /// Group chat (Ф-11/Ф-12; not created by the client yet).
  group,
}

/// A chat: the unit the chat list shows and messages belong to.
///
/// [lastMessageId] and [unreadCount] are kept up to date by the repository
/// in the same transaction as the message writes, so the chat list is one
/// query without per-chat lookups.
class Conversation {
  const Conversation({
    required this.id,
    required this.kind,
    this.peerUserId,
    this.groupId,
    this.lastMessageId,
    this.lastActivity,
    this.unreadCount = 0,
    this.mutedUntil,
    this.pinnedAt,
  });

  factory Conversation.fromRow(Map<String, Object?> r) => Conversation(
        id: r['id'] as String,
        kind: ConversationKind.values.byName(r['kind'] as String),
        peerUserId: r['peer_user_id'] as String?,
        groupId: r['group_id'] as String?,
        lastMessageId: r['last_message_id'] as String?,
        lastActivity: _time(r['last_activity']),
        unreadCount: r['unread_count'] as int? ?? 0,
        mutedUntil: _time(r['muted_until']),
        pinnedAt: _time(r['pinned_at']),
      );

  /// The id of the direct conversation with [peerUserId]. Deterministic, so
  /// creating it is idempotent and needs no lookup.
  static String directId(String peerUserId) => 'direct:$peerUserId';

  /// The id of the group conversation for [groupId].
  static String groupConversationId(String groupId) => 'group:$groupId';

  final String id;
  final ConversationKind kind;

  /// The contact of a direct conversation; null for groups.
  final String? peerUserId;

  /// The group of a group conversation; null for direct chats.
  final String? groupId;
  final String? lastMessageId;

  /// Device time of the last message written here (or of creation).
  final DateTime? lastActivity;

  /// Incoming messages not marked read yet.
  final int unreadCount;

  /// Not used by the UI yet.
  final DateTime? mutedUntil;

  /// Not used by the UI yet.
  final DateTime? pinnedAt;
}

enum AttachmentKind { image, video, file }

enum AttachmentTransferState {
  /// Outgoing: encrypting and padding source file into app storage.
  preparing,

  /// Outgoing: ciphertext prepared on disk, upload reserved / in progress.
  uploading,

  /// Outgoing: PUT finished, waiting for `/complete` response (idempotent retry).
  uploaded,

  /// Outgoing: `/complete` returned `attachment_id`, waiting to encrypt/send envelope.
  committed,

  /// Outgoing: envelope queued or sent; local ciphertext kept for offline viewing.
  done,

  /// Incoming: descriptor received, ciphertext not downloaded yet.
  remote,

  /// Incoming: downloading ciphertext with Range resume.
  downloading,

  /// Incoming: ciphertext downloaded and verified (size, digest, AEAD).
  downloaded,

  /// Incoming: server returned `attachment_expired` or `attachment_not_found`.
  expired,

  /// Incoming: verification failed; ciphertext deleted, cannot be opened.
  corrupted,

  /// Upload or download failed (see [AttachmentRecord.errorCode]).
  failed,

  /// Outgoing upload cancelled by the user.
  cancelled,
}

/// E2EE attachment descriptor carried inside `file` and `group_file` payloads.
class AttachmentDescriptor {
  const AttachmentDescriptor({
    required this.id,
    required this.key,
    required this.digest,
    required this.size,
    required this.name,
    required this.mime,
    required this.kind,
    this.width,
    this.height,
    this.durationMs,
  });

  final String id;
  final Uint8List key;
  final Uint8List digest;
  final int size;
  final String name;
  final String mime;
  final AttachmentKind kind;
  final int? width;
  final int? height;
  final int? durationMs;

  String get displayName =>
      FilenameSanitizer.sanitize(name, kind: kind.name);

  Map<String, Object?> toJson() => {
        'id': id,
        'key': base64Encode(key),
        'digest': base64Encode(digest),
        'size': size,
        'name': name,
        'mime': mime,
        'kind': kind.name,
        if (width != null) 'width': width,
        if (height != null) 'height': height,
        if (durationMs != null) 'duration_ms': durationMs,
      };
}

/// Local database record of a message's attachment (`attachments` table).
/// Keys live only in SQLCipher; on disk only the ciphertext is stored at [localPath].
class AttachmentRecord {
  const AttachmentRecord({
    required this.messageId,
    required this.conversationId,
    required this.outgoing,
    this.attachmentId,
    required this.key,
    required this.digest,
    required this.size,
    required this.paddedSize,
    required this.ciphertextSize,
    required this.name,
    required this.mime,
    required this.kind,
    this.width,
    this.height,
    this.durationMs,
    this.localPath,
    required this.transferState,
    this.uploadId,
    this.uploadUrl,
    this.uploadHeaders,
    this.urlExpiresAt,
    this.uploadExpiresAt,
    this.attachmentExpiresAt,
    this.bytesTransferred = 0,
    this.errorCode,
    required this.createdAt,
  });

  factory AttachmentRecord.fromRow(Map<String, Object?> r) {
    Map<String, String>? headers;
    final rawHeaders = r['upload_headers'] as String?;
    if (rawHeaders != null && rawHeaders.isNotEmpty) {
      headers = (jsonDecode(rawHeaders) as Map).cast<String, String>();
    }
    return AttachmentRecord(
      messageId: r['message_id'] as String,
      conversationId: r['conversation_id'] as String,
      outgoing: r['outgoing'] == 1,
      attachmentId: r['attachment_id'] as String?,
      key: r['key'] as Uint8List,
      digest: r['digest'] as Uint8List,
      size: r['size'] as int,
      paddedSize: r['padded_size'] as int,
      ciphertextSize: r['ciphertext_size'] as int,
      name: r['name'] as String,
      mime: r['mime'] as String,
      kind: AttachmentKind.values.byName(r['kind'] as String),
      width: r['width'] as int?,
      height: r['height'] as int?,
      durationMs: r['duration_ms'] as int?,
      localPath: r['local_path'] as String?,
      transferState:
          AttachmentTransferState.values.byName(r['transfer_state'] as String),
      uploadId: r['upload_id'] as String?,
      uploadUrl: r['upload_url'] as String?,
      uploadHeaders: headers,
      urlExpiresAt: _time(r['url_expires_at']),
      uploadExpiresAt: _time(r['upload_expires_at']),
      attachmentExpiresAt: _time(r['attachment_expires_at']),
      bytesTransferred: r['bytes_transferred'] as int? ?? 0,
      errorCode: r['error_code'] as String?,
      createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
    );
  }

  final String messageId;
  final String conversationId;
  final bool outgoing;
  final String? attachmentId;
  final Uint8List key;
  final Uint8List digest;
  final int size;
  final int paddedSize;
  final int ciphertextSize;
  final String name;
  final String mime;
  final AttachmentKind kind;
  final int? width;
  final int? height;
  final int? durationMs;
  final String? localPath;
  final AttachmentTransferState transferState;
  final String? uploadId;
  final String? uploadUrl;
  final Map<String, String>? uploadHeaders;
  final DateTime? urlExpiresAt;
  final DateTime? uploadExpiresAt;
  final DateTime? attachmentExpiresAt;
  final int bytesTransferred;
  final String? errorCode;
  final DateTime createdAt;

  String get displayName =>
      FilenameSanitizer.sanitize(name, kind: kind.name);

  bool get isReadyLocally =>
      localPath != null &&
      (outgoing
          ? transferState != AttachmentTransferState.cancelled &&
              transferState != AttachmentTransferState.preparing
          : transferState == AttachmentTransferState.downloaded);

  double? get progress => ciphertextSize > 0
      ? (bytesTransferred / ciphertextSize).clamp(0.0, 1.0)
      : null;

  AttachmentDescriptor toDescriptor() => AttachmentDescriptor(
        id: attachmentId!,
        key: key,
        digest: digest,
        size: size,
        name: name,
        mime: mime,
        kind: kind,
        width: width,
        height: height,
        durationMs: durationMs,
      );

  Map<String, Object?> toRow() => {
        'message_id': messageId,
        'conversation_id': conversationId,
        'outgoing': outgoing ? 1 : 0,
        'attachment_id': attachmentId,
        'key': key,
        'digest': digest,
        'size': size,
        'padded_size': paddedSize,
        'ciphertext_size': ciphertextSize,
        'name': name,
        'mime': mime,
        'kind': kind.name,
        'width': width,
        'height': height,
        'duration_ms': durationMs,
        'local_path': localPath,
        'transfer_state': transferState.name,
        'upload_id': uploadId,
        'upload_url': uploadUrl,
        'upload_headers':
            uploadHeaders == null ? null : jsonEncode(uploadHeaders),
        'url_expires_at': urlExpiresAt?.millisecondsSinceEpoch,
        'upload_expires_at': uploadExpiresAt?.millisecondsSinceEpoch,
        'attachment_expires_at': attachmentExpiresAt?.millisecondsSinceEpoch,
        'bytes_transferred': bytesTransferred,
        'error_code': errorCode,
        'created_at': createdAt.millisecondsSinceEpoch,
      };
}

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.conversationId,
    required this.outgoing,
    required this.body,
    required this.sentAt,
    required this.status,
    this.senderUserId,
    this.readAt,
    this.seq,
    this.undeliveredCount = 0,
    this.attachment,
  });

  factory ChatMessage.fromRow(Map<String, Object?> r,
          {AttachmentRecord? attachment}) =>
      ChatMessage(
        seq: r['seq'] as int?,
        id: r['id'] as String,
        conversationId: r['conversation_id'] as String,
        senderUserId: r['sender_user_id'] as String?,
        outgoing: r['outgoing'] == 1,
        body: r['body'] as String,
        sentAt: DateTime.fromMillisecondsSinceEpoch(r['sent_at'] as int),
        status: MessageStatus.values.byName(r['status'] as String),
        readAt: _time(r['read_at']),
        undeliveredCount: r['undelivered_count'] as int? ?? 0,
        attachment: attachment,
      );

  /// Local order: assigned when the message is first written on this device
  /// (monotonic, never reused). Null before the message is stored. History is
  /// sorted and paged by it; [sentAt] (the sender's clock) is only displayed.
  final int? seq;
  final String id;
  final String conversationId;

  /// Who wrote it; null for messages of this account.
  final String? senderUserId;
  final bool outgoing;
  final String body;
  final DateTime sentAt;
  final MessageStatus status;
  final DateTime? readAt;

  /// Number of group members the message could not be delivered to (full queue).
  final int undeliveredCount;

  /// Optional E2EE attachment belonging to this message.
  final AttachmentRecord? attachment;

  ChatMessage withStatus(MessageStatus s, {int? undeliveredCount}) =>
      ChatMessage(
        seq: seq,
        id: id,
        conversationId: conversationId,
        senderUserId: senderUserId,
        outgoing: outgoing,
        body: body,
        sentAt: sentAt,
        status: s,
        readAt: readAt,
        undeliveredCount: undeliveredCount ?? this.undeliveredCount,
        attachment: attachment,
      );

  ChatMessage withAttachment(AttachmentRecord? att) => ChatMessage(
        seq: seq,
        id: id,
        conversationId: conversationId,
        senderUserId: senderUserId,
        outgoing: outgoing,
        body: body,
        sentAt: sentAt,
        status: status,
        readAt: readAt,
        undeliveredCount: undeliveredCount,
        attachment: att,
      );

  /// Columns written on insert ([seq] is assigned by the database).
  Map<String, Object?> toRow() => {
        'id': id,
        'conversation_id': conversationId,
        'sender_user_id': senderUserId,
        'outgoing': outgoing ? 1 : 0,
        'body': body,
        'sent_at': sentAt.millisecondsSinceEpoch,
        'status': status.name,
        'read_at': readAt?.millisecondsSinceEpoch,
        'undelivered_count': undeliveredCount,
      };
}

/// A user blocked by this account (`blocked_users` table, synced from
/// `GET /v1/blocks`). Stored independently of `contacts` so non-contact
/// shared group members can be blocked as well.
class BlockedUser {
  const BlockedUser({
    required this.userId,
    required this.displayName,
    required this.blockedAt,
  });

  factory BlockedUser.fromRow(Map<String, Object?> r) => BlockedUser(
        userId: r['user_id'] as String,
        displayName: r['display_name'] as String? ?? '',
        blockedAt:
            DateTime.fromMillisecondsSinceEpoch(r['blocked_at'] as int),
      );

  factory BlockedUser.fromJson(Map<String, dynamic> j) => BlockedUser(
        userId: j['user_id'] as String,
        displayName: j['display_name'] as String? ?? '',
        blockedAt: DateTime.parse(j['blocked_at'] as String).toLocal(),
      );

  final String userId;
  final String displayName;
  final DateTime blockedAt;
}

/// A conversation with what the chat list shows: the contact (direct) or
/// group, and the latest message.
class ChatSummary {
  const ChatSummary(this.conversation, this.contact, this.last,
      {this.group, this.deferredCount = 0, this.isBlocked = false});
  final Conversation conversation;

  /// The contact of a direct conversation.
  final Contact? contact;

  /// The group of a group conversation.
  final GroupInfo? group;
  final ChatMessage? last;

  /// Envelopes of a direct chat kept under a key the user has not confirmed
  /// ([MessageStatus.deferred]).
  final int deferredCount;

  /// Whether the peer of a direct conversation is currently blocked.
  final bool isBlocked;

  String get id => conversation.id;
  bool get isGroup => conversation.kind == ConversationKind.group;
  String get title =>
      isGroup ? (group?.name ?? '') : (contact?.displayName ?? '');

  /// Chat list order: pinned first, then the chat with the newest message
  /// (by local order), chats without messages last by title.
  /// [ChatRepository.chats] and the chat list provider sort with it.
  static int compare(ChatSummary a, ChatSummary b) {
    final ap = a.conversation.pinnedAt, bp = b.conversation.pinnedAt;
    if ((ap == null) != (bp == null)) return ap == null ? 1 : -1;
    if (ap != null && bp != null && ap != bp) return bp.compareTo(ap);
    final at = a.last?.seq, bt = b.last?.seq;
    if ((at == null) != (bt == null)) return at == null ? 1 : -1;
    if (at != null && bt != null && at != bt) return bt.compareTo(at);
    final byTitle = a.title.compareTo(b.title);
    return byTitle != 0 ? byTitle : a.id.compareTo(b.id);
  }
}

class OutboxEntry {
  const OutboxEntry(
    this.clientMessageId,
    this.messageId,
    this.peer,
    this.deviceId,
    this.ciphertext, {
    this.silent = false,
    this.groupId,
    this.groupVersion,
    this.skdmGroupId,
    this.skdmDistributionId,
    this.attachmentIds = const [],
  });

  const OutboxEntry.group({
    required this.clientMessageId,
    required this.messageId,
    required String this.groupId,
    required int this.groupVersion,
    required this.ciphertext,
    this.attachmentIds = const [],
  })  : peer = null,
        deviceId = null,
        skdmGroupId = null,
        skdmDistributionId = null,
        silent = false;

  final String clientMessageId;

  /// The message this envelope carries; empty for service messages (receipts, SKDM).
  final String messageId;

  /// Recipient user id for direct envelopes; null for group messages.
  final String? peer;

  /// Recipient device id for direct envelopes (or [multiDeviceSentinel] for
  /// multi-device SKDM payloads); null for group messages.
  final String? deviceId;

  /// Group id for group messages; null for direct envelopes.
  final String? groupId;

  /// Membership version at which the group message was encrypted.
  final int? groupVersion;

  /// For SKDM direct envelopes: the group and distribution id this envelope
  /// delivers, so a failed or mismatched send clears `group_skdm_sent`.
  final String? skdmGroupId;
  final String? skdmDistributionId;

  /// Committed attachment ids authorized atomically with this envelope.
  final List<String> attachmentIds;

  final Uint8List ciphertext;
  final bool silent;

  bool get isGroup => groupId != null;

  /// Sentinel [deviceId] when [ciphertext] encodes a JSON list of
  /// `{device_id, ciphertext}` copies for a multi-device recipient.
  static const multiDeviceSentinel = '__multi__';
}

DateTime? _time(Object? ms) =>
    ms is int ? DateTime.fromMillisecondsSinceEpoch(ms) : null;

bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
