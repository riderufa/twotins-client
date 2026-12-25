import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, kDebugMode;
import 'package:uuid/uuid.dart';

import '../../api/api_client.dart';
import '../../crypto/signal_errors.dart';
import '../../crypto/signal_store.dart';
import '../attachments/attachment_service.dart';
import '../chat_repository.dart';
import '../codec/payload_codec.dart';
import '../session/session_service.dart';
import '../transport/api_guard.dart';
import 'contact_service.dart';
import 'message_service.dart' show MessageService, SendBlocked;
import 'outgoing.dart';

/// Group membership, invites and state sync (Ф-11).
///
/// The server stores membership, roles, version and event log, never group
/// names or crypto state. Names travel E2EE in the invite `payload` (1:1
/// Signal session, committed with the session state) and in `rename` group
/// messages (Stage 2).
class GroupService {
  GroupService({
    required this.api,
    required this.repo,
    required this.guard,
    required this.sessions,
    required this.contacts,
    required this.outgoing,
    required this.store,
    required this.userId,
    this.attachments,
    this.onAttachmentReceived,
    this.onBackgroundUploadDone,
    this.onBackgroundUploadRetry,
    bool Function()? stopped,
    DateTime Function()? clock,
  })  : _stopped = stopped ?? (() => false),
        _now = clock ?? DateTime.now;

  final ApiClient api;
  final ChatRepository repo;
  final ApiGuard guard;
  final SessionService sessions;
  final ContactService contacts;
  final Outgoing outgoing;
  final SignalStore store;
  final String userId;
  final AttachmentService? attachments;
  final void Function(AttachmentRecord attachment)? onAttachmentReceived;
  final void Function()? onBackgroundUploadDone;
  final void Function()? onBackgroundUploadRetry;
  final bool Function() _stopped;
  final DateTime Function() _now;

  /// Optional test hook invoked right after `ensureSenderKeyDistributed` and
  /// before the encryption transaction opens, to deterministically test a
  /// concurrent `remove` arriving in between.
  Future<void> Function()? onBeforeEncrypt;

  static const _uuid = Uuid();
  static const _maxEncryptRetries = 5;

  /// Per-group serialization for queueing, pending preparation, and attachment
  /// finalization so sends in group A never block group B, while order inside
  /// a single group is preserved and no pending message is encrypted twice.
  final _groupSendTails = <String, Future<void>>{};

  Future<T> _serialGroupSend<T>(String groupId, Future<T> Function() f) {
    final prev = _groupSendTails[groupId] ?? Future<void>.value();
    final run = prev.then((_) => f());
    late final Future<void> tail;
    tail = run.then((_) {}, onError: (Object _) {}).whenComplete(() {
      if (identical(_groupSendTails[groupId], tail)) {
        _groupSendTails.remove(groupId);
      }
    });
    _groupSendTails[groupId] = tail;
    return run;
  }

  /// Per-group backoff when `/v1/keys/claim` returns `rate_limited`.
  final _rateLimitUntil = <String, DateTime>{};
  final _rateLimitDelaySec = <String, int>{};

  void _recordRateLimit(String groupId) {
    final sec = _rateLimitDelaySec[groupId] ?? 2;
    _rateLimitUntil[groupId] = _now().add(Duration(seconds: sec));
    _rateLimitDelaySec[groupId] = (sec * 2).clamp(2, 60);
  }

  void _clearRateLimit(String groupId) {
    _rateLimitUntil.remove(groupId);
    _rateLimitDelaySec.remove(groupId);
  }

  /// Creates a new group on the server and stores its local name.
  Future<GroupInfo> createGroup(String name) => guard(() async {
        final trimmed = name.trim();
        final j = await api.authPost('/v1/groups', {
          'client_request_id': _uuid.v4(),
        });
        await repo.write((w) => repo.upsertGroupSnapshot(
              w,
              j,
              name: trimmed,
              recordJoinedNotice: true,
            ));
        return (await repo.group(j['group_id'] as String))!;
      });

  /// Syncs all active groups from `GET /v1/groups`. Any locally-active group
  /// that disappeared from the server list is synced through `/state` so a
  /// removal or closure is reflected locally.
  Future<void> syncGroups() => guard(() async {
        final j = await api.authGet('/v1/groups');
        final serverGroups =
            (j['groups'] as List? ?? const []).cast<Map<String, dynamic>>();
        final serverIds = <String>{};
        for (final g in serverGroups) {
          final gid = g['group_id'] as String;
          serverIds.add(gid);
          final local = await repo.group(gid);
          final serverVer = g['version'] as int;
          if (local == null) {
            await repo.write((w) => repo.upsertGroupSnapshot(
                  w,
                  g,
                  recordJoinedNotice: true,
                ));
          } else if (serverVer > local.version) {
            await syncGroupState(gid);
          } else {
            await repo.write((w) => repo.upsertGroupSnapshot(w, g));
          }
        }
        // Locally active groups missing from GET /v1/groups: sync /state to
        // pick up removal or closure.
        for (final local in await repo.groups()) {
          if (local.isActiveMember && !serverIds.contains(local.groupId)) {
            await syncGroupState(local.groupId);
          }
        }
      });

  /// Catches up [groupId] from `GET /v1/groups/{id}/state` using the stored
  /// cursor. Rotates this device's sender key if any newly seen event is a
  /// `remove` or `leave` of another member.
  Future<GroupInfo?> syncGroupState(String groupId, {ChatChanges? into}) =>
      guard(() async {
        final local = await repo.group(groupId);
        var cursor = local?.stateCursor;
        final knownVersion = local?.version ?? -1;
        Map<String, dynamic>? latestGroup;
        var rotate = false;
        final ownerUpdates = <(int, String)>[];

        try {
          while (true) {
            final q = cursor == null ? '' : '&cursor=$cursor';
            final page =
                await api.authGet('/v1/groups/$groupId/state?limit=100$q');
            latestGroup = page['group'] as Map<String, dynamic>?;
            final events = (page['events'] as List? ?? const [])
                .cast<Map<String, dynamic>>();
            for (final ev in events) {
              final evVer = ev['version'] as int? ?? 0;
              final kind = ev['kind'] as String? ?? '';
              final actor = ev['actor_user_id'] as String?;
              final target = ev['target_user_id'] as String?;
              if (kind == 'create' && actor != null) {
                ownerUpdates.add((evVer, actor));
              } else if (kind == 'transfer_owner' && target != null) {
                ownerUpdates.add((evVer, target));
              }
              if (evVer > knownVersion) {
                if (kind == 'remove' && target != null && target != userId) {
                  rotate = true;
                } else if (kind == 'leave' &&
                    actor != null &&
                    actor != userId) {
                  rotate = true;
                }
              }
            }
            final next = page['next_cursor'] as String?;
            if (next != null && next.isNotEmpty) cursor = next;
            if (page['has_more'] != true) break;
          }
        } on ApiException catch (e) {
          if (e.code == 'group_not_found') return await repo.group(groupId);
          rethrow;
        }

        if (latestGroup == null) return await repo.group(groupId);
        await repo.write(into: into, (w) async {
          await repo.upsertGroupSnapshot(
            w,
            latestGroup!,
            stateCursor: cursor,
            rotateSenderKey: rotate,
            recordJoinedNotice: local == null,
            recordOwnerAtSnapshotVersion: ownerUpdates.isEmpty,
          );
          for (final (ver, owner) in ownerUpdates) {
            await repo.recordOwnerHistory(w.t, groupId, ver, owner);
          }
        });
        return repo.group(groupId);
      });

  /// Invites [inviteeUserId] (must be a contact) to [groupId]. The group name
  /// is encrypted E2EE using the 1:1 Signal session with the invitee and sent
  /// as the opaque invite `payload`.
  Future<GroupInviteInfo> inviteContact(String groupId, String inviteeUserId) =>
      guard(() async {
        final group = await repo.group(groupId);
        if (group == null) throw const SendBlocked('group_not_found');
        var contact = await contacts.get(inviteeUserId);
        contact ??= await contacts.refresh(inviteeUserId);
        if (contact == null) throw const SendBlocked('not_a_contact');
        if (contact.isDeleted) throw const SendBlocked('account_deleted');
        if (await repo.isBlocked(repo.db, inviteeUserId)) {
          throw const SendBlocked('user_blocked');
        }
        if (contact.needsConfirmation || contact.deviceId == null) {
          throw const SendBlocked('key_changed');
        }

        final deviceId = contact.deviceId!;
        var bundle = await _bundleIfNeeded(contact);
        if (bundle == null && !await sessions.hasSession(deviceId)) {
          throw const SendBlocked('no_pq_keys');
        }

        late Uint8List ciphertext;
        final payload = PayloadCodec.groupInvite(groupId, group.name);
        await sessions.encrypt(deviceId, bundle, payload,
            persist: (_, ct) async {
          ciphertext = ct;
        });

        final j = await api.authPost('/v1/groups/$groupId/invites', {
          'user_id': inviteeUserId,
          'payload': base64Encode(ciphertext),
        });
        return GroupInviteInfo(
          inviteId: j['invite_id'] as String,
          groupId: j['group_id'] as String,
          inviterId: j['inviter_id'] as String,
          inviterName: j['inviter_name'] as String? ?? '',
          groupName: group.name,
          status: j['status'] as String? ?? 'pending',
          createdAt: DateTime.parse(j['created_at'] as String),
        );
      });

  Future<dynamic> _bundleIfNeeded(Contact contact) async {
    final deviceId = contact.deviceId!;
    if (await sessions.hasSession(deviceId)) {
      if (await repo.markUntrustedStoredKey(contact)) {
        throw const SendBlocked('key_changed');
      }
      return null;
    }
    final devices = await sessions.claim(contact.userId);
    if (devices.isEmpty) throw const SendBlocked('no_device');
    final b = devices.first;
    if (b.deviceId != deviceId ||
        b.identityKey !=
            (contact.identityKey == null
                ? null
                : base64Encode(contact.identityKey!))) {
      await contacts.refresh(contact.userId);
      throw const SendBlocked('key_changed');
    }
    return b.bundle;
  }

  /// Syncs incoming pending invites from `GET /v1/group-invites` and decrypts
  /// any newly seen invite's E2EE `payload` once (atomically with the 1:1
  /// Signal session state).
  Future<void> syncGroupInvites() => guard(() async {
        final j = await api.authGet('/v1/group-invites');
        final list =
            (j['invites'] as List? ?? const []).cast<Map<String, dynamic>>();
        final serverPendingIds = <String>{};

        for (final inv in list) {
          final inviteId = inv['invite_id'] as String;
          final groupId = inv['group_id'] as String;
          final inviterId = inv['inviter_id'] as String;
          final inviterName = inv['inviter_name'] as String? ?? '';
          final status = inv['status'] as String? ?? 'pending';
          final createdAt = inv['created_at'] as String;
          final payloadB64 = inv['payload'] as String?;
          final payloadBytes = (payloadB64 == null || payloadB64.isEmpty)
              ? null
              : base64Decode(payloadB64);

          if (status == 'pending') serverPendingIds.add(inviteId);

          final existing = await repo.groupInvite(inviteId);
          if (existing != null) {
            if (existing.status != status) {
              await repo.write(
                  (w) => repo.updateGroupInviteStatus(w, inviteId, status));
            }
            continue;
          }

          // New invite: decrypt payload once if present.
          var stored = false;
          if (payloadBytes != null && payloadBytes.length > 1) {
            var inviter = await contacts.get(inviterId);
            inviter ??= await contacts.refresh(inviterId);
            final inviterDevice = inviter?.deviceId;
            if (inviterDevice != null) {
              final type = payloadBytes[0];
              final body = Uint8List.sublistView(payloadBytes, 1);
              final localChanges = ChatChanges();
              try {
                await sessions.decrypt<Payload>(
                  inviterDevice,
                  type,
                  body,
                  parse: PayloadCodec.decode,
                  persist: (t, p) async {
                    final w = ChatWriter(t, localChanges);
                    final name = (p is GroupInvitePayload &&
                            p.groupId == groupId)
                        ? p.name
                        : null;
                    await repo.upsertGroupInviteIn(
                      w,
                      inviteId: inviteId,
                      groupId: groupId,
                      inviterId: inviterId,
                      inviterName: inviterName,
                      groupName: name,
                      status: status,
                      payload: payloadBytes,
                      createdAt: createdAt,
                    );
                  },
                );
                repo.publish(localChanges);
                stored = true;
              } on DecryptFailure {
                // Keep invite with null groupName so user can still respond.
              }
            }
          }

          if (!stored) {
            await repo.write((w) => repo.upsertGroupInviteIn(
                  w,
                  inviteId: inviteId,
                  groupId: groupId,
                  inviterId: inviterId,
                  inviterName: inviterName,
                  groupName: null,
                  status: status,
                  payload: payloadBytes,
                  createdAt: createdAt,
                ));
          }
        }

        // Any locally pending invite no longer pending on the server.
        final localPending = await repo.pendingGroupInvites();
        for (final inv in localPending) {
          if (!serverPendingIds.contains(inv.inviteId)) {
            await repo.write((w) =>
                repo.updateGroupInviteStatus(w, inv.inviteId, 'cancelled'));
          }
        }
      });

  /// Accepts or declines an incoming group invite.
  Future<GroupInfo?> respondInvite(String inviteId, {required bool accept}) =>
      guard(() async {
        final local = await repo.groupInvite(inviteId);
        final resp = await api.authPost('/v1/group-invites/$inviteId/respond', {
          'accept': accept,
        });
        final inv = resp['invite'] as Map<String, dynamic>?;
        final newStatus =
            inv?['status'] as String? ?? (accept ? 'accepted' : 'declined');
        final groupJson = resp['group'] as Map<String, dynamic>?;

        await repo.write((w) async {
          if (local != null) {
            await repo.updateGroupInviteStatus(w, inviteId, newStatus);
          }
          if (accept && groupJson != null) {
            await repo.upsertGroupSnapshot(
              w,
              groupJson,
              name: local?.groupName,
              rotateSenderKey: true,
              recordJoinedNotice: true,
            );
          }
        });
        if (accept && groupJson != null) {
          return repo.group(groupJson['group_id'] as String);
        }
        return null;
      });

  Future<void> removeMember(String groupId, String targetUserId) =>
      _submitChange(groupId, 'remove', targetUserId: targetUserId);

  Future<void> transferOwner(String groupId, String targetUserId) =>
      _submitChange(groupId, 'transfer_owner', targetUserId: targetUserId);

  Future<void> leaveGroup(String groupId) => _submitChange(groupId, 'leave');

  Future<void> closeGroup(String groupId) => _submitChange(groupId, 'close');

  Future<void> _submitChange(
    String groupId,
    String kind, {
    String? targetUserId,
  }) =>
      guard(() async {
        final local = await repo.group(groupId);
        if (local == null) throw const SendBlocked('group_not_found');
        final Map<String, dynamic> resp;
        try {
          resp = await api.authPost('/v1/groups/$groupId/changes', {
            'client_change_id': _uuid.v4(),
            'kind': kind,
            'expected_version': local.version,
            'target_user_id': ?targetUserId,
          });
        } on ApiException catch (e) {
          if (e.code == 'stale_group_version') {
            await syncGroupState(groupId);
          }
          rethrow;
        }
        final newVer = resp['version'] as int;
        final resultKind = resp['kind'] as String? ?? kind;
        if (newVer != local.version + 1) {
          await syncGroupState(groupId);
          return;
        }
        await repo.write((w) => _applyMembershipEvent(
              w,
              groupId: groupId,
              newVersion: newVer,
              kind: resultKind,
              actorUserId: userId,
              targetUserId: targetUserId,
            ));
      });

  /// Handles a `group_event` entry from `/v1/inbox` (or parked in `pending_envelopes`).
  Future<void> handleGroupEvent(
      Map<String, dynamic> env, ChatChanges changes) async {
    final envelopeId = env['envelope_id'] as String;
    final groupId = env['group_id'] as String?;
    final groupVersion = env['group_version'] as int?;
    final ev = (env['event'] as Map?)?.cast<String, dynamic>();
    if (groupId == null || groupVersion == null || ev == null) {
      await repo.db.transaction((t) => repo.markSeen(t, envelopeId));
      return;
    }

    final kind = ev['kind'] as String? ?? '';
    final actor = ev['actor_user_id'] as String?;
    final target = ev['target_user_id'] as String?;
    final local = await repo.group(groupId);

    // Events that introduce new member info / devices or skip versions sync
    // from /state so display names and device keys are always complete.
    if (local == null ||
        groupVersion > local.version + 1 ||
        kind == 'add' ||
        kind == 'member_device_changed') {
      await syncGroupState(groupId, into: changes);
      await repo.db.transaction((t) => repo.markSeen(t, envelopeId));
      return;
    }

    if (groupVersion <= local.version) {
      await repo.db.transaction((t) => repo.markSeen(t, envelopeId));
      return;
    }

    await repo.write(into: changes, (w) async {
      await _applyMembershipEvent(
        w,
        groupId: groupId,
        newVersion: groupVersion,
        kind: kind,
        actorUserId: actor,
        targetUserId: target,
      );
      await repo.markSeen(w.t, envelopeId);
    });
  }

  /// Applies a single in-order membership event (version == local.version + 1)
  /// inside [w]. Rotates this device's sender key on `remove` or `leave` of
  /// another member.
  Future<void> _applyMembershipEvent(
    ChatWriter w, {
    required String groupId,
    required int newVersion,
    required String kind,
    String? actorUserId,
    String? targetUserId,
  }) async {
    final t = w.t;
    final convId = Conversation.groupConversationId(groupId);
    switch (kind) {
      case 'remove':
        if (targetUserId != null) {
          await t.delete('group_members',
              where: 'group_id = ? AND user_id = ?',
              whereArgs: [groupId, targetUserId]);
          await t.delete('group_member_devices',
              where: 'group_id = ? AND user_id = ?',
              whereArgs: [groupId, targetUserId]);
          if (targetUserId == userId) {
            await t.update('groups', {'version': newVersion, 'my_role': null},
                where: 'group_id = ?', whereArgs: [groupId]);
          } else {
            await t.update('groups', {'version': newVersion},
                where: 'group_id = ?', whereArgs: [groupId]);
          }
          // Always invalidate own sender key on remove (whether another member
          // was removed or we were removed and might re-join later).
          await repo.invalidateOwnSenderKey(t, groupId);
        }
      case 'leave':
        if (actorUserId != null) {
          await t.delete('group_members',
              where: 'group_id = ? AND user_id = ?',
              whereArgs: [groupId, actorUserId]);
          await t.delete('group_member_devices',
              where: 'group_id = ? AND user_id = ?',
              whereArgs: [groupId, actorUserId]);
          if (actorUserId == userId) {
            await t.update('groups', {'version': newVersion, 'my_role': null},
                where: 'group_id = ?', whereArgs: [groupId]);
          } else {
            await t.update('groups', {'version': newVersion},
                where: 'group_id = ?', whereArgs: [groupId]);
          }
          await repo.invalidateOwnSenderKey(t, groupId);
        }
      case 'close':
        await t.update(
            'groups', {'version': newVersion, 'closed': 1, 'my_role': null},
            where: 'group_id = ?', whereArgs: [groupId]);
        await repo.invalidateOwnSenderKey(t, groupId);
      case 'transfer_owner':
        if (targetUserId != null) {
          await t.update('group_members', {'role': 'member'},
              where: "group_id = ? AND role = 'owner'", whereArgs: [groupId]);
          await t.update('group_members', {'role': 'owner'},
              where: 'group_id = ? AND user_id = ?',
              whereArgs: [groupId, targetUserId]);
          final myRole = targetUserId == userId
              ? 'owner'
              : (actorUserId == userId ? 'member' : null);
          await t.update(
              'groups',
              {
                'version': newVersion,
                'owner_id': targetUserId,
                'my_role': ?myRole,
              },
              where: 'group_id = ?',
              whereArgs: [groupId]);
          await repo.recordOwnerHistory(t, groupId, newVersion, targetUserId);
        }
      default:
        await t.update('groups', {'version': newVersion},
            where: 'group_id = ?', whereArgs: [groupId]);
    }
    w.changes.conversation(convId);
  }

  /// Resolves a sender's display name in [groupId]: member name → contact name
  /// → null (UI falls back to localized "Member").
  Future<String?> senderName(String groupId, String senderUserId) async {
    final members = await repo.groupMembers(groupId);
    for (final m in members) {
      if (m.userId == senderUserId && m.displayName.isNotEmpty) {
        return m.displayName;
      }
    }
    final c = await repo.contact(senderUserId);
    return c?.displayName;
  }

  /// Marks all unread incoming messages in a group conversation read locally
  /// (groups do not send read receipts).
  Future<void> markGroupReadLocal(String groupId) async {
    final convId = Conversation.groupConversationId(groupId);
    final ids = await repo.unreadIncomingIds(convId);
    if (ids.isEmpty) return;
    await repo.markIncomingRead(convId, ids, _now());
  }

  // ------------------------------------------------------------- sender keys (Ф-12)

  /// Ensures this device has an active sender key (`my_distribution_id`) for
  /// [groupId] and that its SKDM has been queued (as a silent 1:1 envelope
  /// through [Outgoing]) for every verified active device of every other
  /// member that has not yet received it.
  ///
  /// Key verification before sending SKDM:
  /// - Existing contact: claimed device and identity key must match `contacts`
  ///   (just like `Outgoing._target`). On mismatch the contact is refreshed; if
  ///   still mismatched or `keyChanged`, a warning is recorded and SKDM is NOT
  ///   sent.
  /// - Non-contact member: claimed devices and keys are compared against
  ///   `group_member_devices` populated from `/state` (never overwritten from
  ///   the same `keys/claim` response). On mismatch SKDM is NOT sent.
  ///
  /// Returns `(distributionId, groupVersion)` observed at distribution time.
  Future<(String, int)> ensureSenderKeyDistributed(String groupId) =>
      guard(() async {
        var group = await repo.group(groupId);
        if (group == null || !group.isActiveMember) {
          throw const SendBlocked('group_not_member');
        }
        var distId = group.myDistributionId;
        late Uint8List skdmBytes;
        if (distId == null) {
          final fresh = _uuid.v4();
          distId = fresh;
          await store.unit<void>((u) async {
            skdmBytes = await u.createSenderKeyDistribution(fresh);
            await repo.setOwnDistributionId(u.transaction, groupId, fresh);
          });
        } else {
          final existing = distId;
          await store.unit<void>((u) async {
            skdmBytes = await u.createSenderKeyDistribution(existing);
          });
        }

        final distVersion = group.version;
        final members = await repo.groupMembers(groupId);
        var cachedDevices = await repo.groupMemberDevices(groupId);
        final sentDevices = await repo.skdmSentDevices(groupId, distId);

        Map<String, List<GroupMemberDevice>> indexByUser(
            List<GroupMemberDevice> list) {
          final map = <String, List<GroupMemberDevice>>{};
          for (final d in list) {
            map.putIfAbsent(d.userId, () => []).add(d);
          }
          return map;
        }

        var byUser = indexByUser(cachedDevices);
        final skdmPayload = PayloadCodec.skdm(groupId, distId, skdmBytes);

        for (final m in members) {
          if (m.userId == userId) continue;
          final contact = await contacts.get(m.userId);
          if (contact != null) {
            // Contact path: pick the device matching contact.deviceId and its
            // verified key (skipping other devices until Ф-27). Never write a
            // foreign device's key into contacts.identity_key.
            if (contact.needsConfirmation || contact.deviceId == null) continue;
            if (sentDevices.contains(contact.deviceId!)) continue;
            // A session on a key the user has not confirmed does not get the
            // sender key (the chat shows "key changed").
            if (await repo.markUntrustedStoredKey(contact)) continue;

            final claimed = await sessions.claim(m.userId);
            if (claimed.isEmpty) {
              await contacts.refresh(m.userId);
              continue;
            }
            final expectedB64 = contact.identityKey == null
                ? null
                : base64Encode(contact.identityKey!);
            ClaimedDevice? findById(String id) {
              for (final d in claimed) {
                if (d.deviceId == id) return d;
              }
              return null;
            }

            var target = findById(contact.deviceId!);
            if (target == null || target.identityKey != expectedB64) {
              final sameDeviceWrongKey =
                  target != null && target.identityKey != expectedB64;
              final refreshed = await contacts.refresh(m.userId);
              final refreshedB64 = refreshed?.identityKey == null
                  ? null
                  : base64Encode(refreshed!.identityKey!);
              final refreshedTarget = refreshed?.deviceId == null
                  ? null
                  : findById(refreshed!.deviceId!);
              if (refreshed != null &&
                  !refreshed.needsConfirmation &&
                  refreshedTarget != null &&
                  refreshedTarget.identityKey == refreshedB64) {
                target = refreshedTarget;
              } else {
                // Only warn on key change if the contact's OWN device was
                // returned with a different key (never overwrite with a
                // foreign device's key).
                if (sameDeviceWrongKey &&
                    refreshed != null &&
                    !refreshed.needsConfirmation &&
                    target.identityKey != null) {
                  await repo.write((w) => repo.markKeyMismatch(
                        w,
                        m.userId,
                        contact.deviceId!,
                        base64Decode(target!.identityKey!),
                      ));
                }
                continue;
              }
            }

            final targets = [target];
            final queued = await outgoing.queueForDevices(
              m.userId,
              targets,
              payload: skdmPayload,
              skdmGroupId: groupId,
              skdmDistributionId: distId,
              persist: (w) async {
                for (final d in targets) {
                  await repo.markSkdmSent(
                      w.t, groupId, distId!, m.userId, d.deviceId);
                }
              },
            );
            if (queued) {
              for (final d in targets) {
                sentDevices.add(d.deviceId);
              }
            }
            continue;
          }

          // Non-contact member path: compare claimed devices against /state
          // (`group_member_devices`), never overwriting from the same claim.
          var known = byUser[m.userId] ?? const [];
          // A member whose devices this client refused in the latest
          // snapshot (shown on the group screen) gets no sender key; the
          // state is not re-read for them on every send.
          if (known.isEmpty && !m.hasDeviceProblem) {
            await syncGroupState(groupId);
            cachedDevices = await repo.groupMemberDevices(groupId);
            byUser = indexByUser(cachedDevices);
            known = byUser[m.userId] ?? const [];
          }
          if (known.isEmpty) continue;
          if (known.every((d) => sentDevices.contains(d.deviceId))) continue;

          final claimed = await sessions.claim(m.userId);
          if (claimed.isEmpty) continue;

          final knownById = {for (final d in known) d.deviceId: d};
          final allMatchState = claimed.every((c) {
            final k = knownById[c.deviceId];
            if (k == null || k.identityKey == null || c.identityKey == null) {
              return false;
            }
            return c.identityKey == base64Encode(k.identityKey!);
          });
          if (!allMatchState) {
            // Server's /keys/claim disagrees with /state: do not overwrite
            // group_member_devices and do not send SKDM.
            continue;
          }

          if (claimed.every((d) => sentDevices.contains(d.deviceId))) continue;

          final queued = await outgoing.queueForDevices(
            m.userId,
            claimed,
            payload: skdmPayload,
            skdmGroupId: groupId,
            skdmDistributionId: distId,
            persist: (w) async {
              for (final d in claimed) {
                await repo.markSkdmSent(
                    w.t, groupId, distId!, m.userId, d.deviceId);
              }
            },
          );
          if (queued) {
            for (final d in claimed) {
              sentDevices.add(d.deviceId);
            }
          }
        }
        return (distId, distVersion);
      });

  /// Atomically verifies inside [SignalStore.unit] that `my_distribution_id`
  /// and `groups.version` still match what [ensureSenderKeyDistributed]
  /// distributed for; if a concurrent membership event (e.g. `remove`) arrived
  /// in between, rolls back and retries with a freshly distributed key.
  Future<void> _encryptAndQueueGroup({
    required String groupId,
    required Uint8List payload,
    required String messageId,
    bool requireOwner = false,
    String? replaceOutboxClientMessageId,
    List<String> attachmentIds = const [],
    Future<void> Function(ChatWriter w, int groupVersion)? persistBeforeEnqueue,
  }) async {
    for (var attempt = 0; attempt < _maxEncryptRetries; attempt++) {
      final (distId, distVersion) = await ensureSenderKeyDistributed(groupId);
      if (onBeforeEncrypt != null) await onBeforeEncrypt!();

      final changes = ChatChanges();
      try {
        await store.unit<Uint8List>(
          (u) async {
            final rows = await u.transaction.query('groups',
                where: 'group_id = ?', whereArgs: [groupId]);
            if (rows.isEmpty) throw const SendBlocked('group_not_found');
            final current = GroupInfo.fromRow(rows.first);
            if (!current.isActiveMember) {
              throw const SendBlocked('group_not_member');
            }
            if (requireOwner && !current.isOwner) {
              throw const SendBlocked('group_forbidden');
            }
            if (current.myDistributionId != distId ||
                current.version != distVersion) {
              throw const _SenderKeyChanged();
            }
            return u.encryptGroup(distId, payload);
          },
          persist: (t, ct) async {
            final w = ChatWriter(t, changes);
            if (replaceOutboxClientMessageId != null) {
              await t.delete('outbox',
                  where: 'client_message_id = ?',
                  whereArgs: [replaceOutboxClientMessageId]);
            }
            await persistBeforeEnqueue?.call(w, distVersion);
            await repo.enqueue(
              w,
              OutboxEntry.group(
                clientMessageId: _uuid.v7(),
                messageId: messageId,
                groupId: groupId,
                groupVersion: distVersion,
                ciphertext: ct,
                attachmentIds: attachmentIds,
              ),
            );
          },
        );
        repo.publish(changes);
        return;
      } on _SenderKeyChanged {
        continue;
      }
    }
    throw const SendBlocked('stale_group_version');
  }

  /// Errors after which a later key-claim or send attempt may succeed.
  static bool _transient(Object e) => isTransientApiError(e);

  /// Encrypts a text message for [groupId] with this device's sender key and
  /// queues it in the outbox (after queuing any needed SKDMs). If offline (or
  /// on a transient server error while claiming member keys), keeps the message
  /// in `messages` as [MessageStatus.pending] without an outbox row so it is
  /// distributed, encrypted, and sent in order when connectivity returns.
  Future<String> sendGroupText(String groupId, String text) =>
      _serialGroupSend(groupId, () async {
        final group = await repo.group(groupId);
        if (group == null || !group.isActiveMember) {
          throw const SendBlocked('group_not_member');
        }
        final convId = Conversation.groupConversationId(groupId);
        final msgId = _uuid.v7();
        final now = _now();
        final msg = ChatMessage(
          id: msgId,
          conversationId: convId,
          outgoing: true,
          body: text,
          sentAt: now,
          status: MessageStatus.pending,
        );
        final d = await _drainPendingGroup(groupId);
        if (d.deferred) {
          // Earlier pending group message(s) or uploading attachment(s) still
          // wait: keep this one behind them in strict seq order.
          await repo.storeOutgoing(msg);
          return msgId;
        }
        final payload = PayloadCodec.groupText(msgId, text, now);
        try {
          await _encryptAndQueueGroup(
            groupId: groupId,
            payload: payload,
            messageId: msgId,
            persistBeforeEnqueue: (w, _) => repo.saveOutgoing(w, msg),
          );
          _clearRateLimit(groupId);
        } on SendBlocked catch (b) {
          if (b.reason == 'stale_group_version') {
            await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
            return msgId;
          }
          rethrow;
        } on Object catch (e) {
          if (_transient(e) || (e is ApiException && e.isUpdateRequired)) {
            if (e is ApiException && e.code == 'rate_limited') {
              _recordRateLimit(groupId);
            }
            await repo.storeOutgoing(msg);
            return msgId;
          }
          if (e is ApiException && !e.isSessionTerminal) {
            await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
            return msgId;
          }
          rethrow;
        }
        return msgId;
      });

  /// Encrypts and enqueues any ready unencrypted [MessageStatus.pending] /
  /// [MessageStatus.uploading] messages of [groupId] in strict `seq` order.
  /// Unuploaded attachments are kicked off in the background (outside
  /// `beforeFlush` and outside [_serialGroupSend]) so slow uploads never block
  /// other chats or already-ready outbox rows. Returns `true` if any stayed
  /// pending due to a transient claim error and needs a retry.
  Future<bool> preparePending(String groupId) async {
    final until = _rateLimitUntil[groupId];
    if (until != null && _now().isBefore(until)) {
      return true;
    }
    final step = await _serialGroupSend<_GroupPrepareStep>(groupId, () async {
      final innerUntil = _rateLimitUntil[groupId];
      if (innerUntil != null && _now().isBefore(innerUntil)) {
        return const _GroupPrepareStep.retry();
      }
      final d = await _drainPendingGroup(groupId);
      if (d.needsUploadMessageId != null) {
        return _GroupPrepareStep.upload(d.needsUploadMessageId!);
      }
      if (d.uploadingInBackground) {
        return const _GroupPrepareStep.done();
      }
      if (!d.deferred) {
        _clearRateLimit(groupId);
        return const _GroupPrepareStep.done();
      }
      return d.needsRetry
          ? const _GroupPrepareStep.retry()
          : const _GroupPrepareStep.done();
    });

    final uploadId = step.uploadMessageId;
    if (uploadId != null) {
      _startBackgroundUpload(groupId, uploadId);
      return false;
    }
    return step.needsRetry;
  }

  void _startBackgroundUpload(String groupId, String messageId) {
    final attSvc = attachments;
    if (attSvc == null || _stopped() || attSvc.isUploading(messageId)) return;
    unawaited(_runBackgroundUpload(groupId, messageId));
  }

  Future<void> _runBackgroundUpload(String groupId, String messageId) async {
    final attSvc = attachments;
    if (attSvc == null || _stopped()) return;
    try {
      await attSvc.ensureUploadedForSend(messageId);
      if (!_stopped()) onBackgroundUploadDone?.call();
    } on AttachmentDisposedException {
      return;
    } on AttachmentCancelledException {
      if (_stopped()) return;
      await _markFailedIfNotCancelled(messageId);
      onBackgroundUploadDone?.call();
    } on SessionReplacedException catch (e) {
      if (_stopped()) return;
      await _markUploadingAsPending(messageId);
      if (e.hasSession) onBackgroundUploadRetry?.call();
    } on NetworkException {
      if (_stopped()) return;
      await _markUploadingAsPending(messageId);
      onBackgroundUploadRetry?.call();
    } on Object catch (e, st) {
      if (_stopped()) return;
      if (e is ApiException && (e.isSessionTerminal || e.isUpdateRequired)) {
        return;
      }
      if (_isPermanentMessageError(e)) {
        if (kDebugMode && e is! ApiException) {
          debugPrint(
              'GroupService._runBackgroundUpload($messageId) failed: $e\n$st');
        }
        await _markFailedIfNotCancelled(messageId);
        onBackgroundUploadDone?.call();
        return;
      }
      if (kDebugMode) {
        debugPrint(
            'GroupService._runBackgroundUpload($messageId) unexpected: $e\n$st');
      }
      onBackgroundUploadRetry?.call();
    }
  }

  static bool _isPermanentMessageError(Object e) =>
      e is ApiException ||
      e is StateError ||
      e is SendBlocked ||
      e is SignalProtocolException ||
      e is AttachmentCancelledException ||
      e is AttachmentTooLargeException ||
      e is AttachmentIoException ||
      e is AttachmentDiskSpaceException ||
      e is AttachmentCorruptedException;

  Future<void> _markUploadingAsPending(String messageId) =>
      repo.updateAttachmentMessageStatusIfNotCancelled(
        messageId,
        MessageStatus.pending,
        onlyFrom: const {MessageStatus.uploading},
      );

  Future<void> _markFailedIfNotCancelled(String messageId) =>
      repo.updateAttachmentMessageStatusIfNotCancelled(
        messageId,
        MessageStatus.failed,
      );

  Future<_GroupDrainResult> _drainPendingGroup(String groupId) async {
    final convId = Conversation.groupConversationId(groupId);
    final pending = await repo.unencryptedPending(convId);
    if (pending.isEmpty) return const _GroupDrainResult();
    for (var i = 0; i < pending.length; i++) {
      final msg = pending[i];
      if (msg.attachment != null) {
        final att = msg.attachment!;
        if (att.transferState == AttachmentTransferState.cancelled) {
          if (msg.status != MessageStatus.failed) {
            await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
          }
          continue;
        }
        final attSvc = attachments;
        if (attSvc != null && attSvc.isUploading(msg.id)) {
          return const _GroupDrainResult(
            deferred: true,
            uploadingInBackground: true,
          );
        }
        if (attSvc != null && attSvc.needsUpload(att)) {
          return _GroupDrainResult(
            deferred: true,
            needsUploadMessageId: msg.id,
          );
        }
      }
      try {
        if (msg.attachment != null) {
          await _queueGroupAttachment(groupId, msg);
        } else {
          final payload = PayloadCodec.groupText(msg.id, msg.body, msg.sentAt);
          await _encryptAndQueueGroup(
            groupId: groupId,
            payload: payload,
            messageId: msg.id,
            persistBeforeEnqueue: (w, _) =>
                repo.saveOutgoing(w, msg.withStatus(MessageStatus.pending)),
          );
        }
      } on AttachmentCancelledException {
        if (msg.status != MessageStatus.failed) {
          await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
        }
        continue;
      } on SendBlocked catch (b) {
        if (b.reason == 'group_not_member' || b.reason == 'group_not_found') {
          for (var j = i; j < pending.length; j++) {
            await repo
                .storeOutgoing(pending[j].withStatus(MessageStatus.failed));
          }
          return const _GroupDrainResult();
        }
        // Single-message failure (e.g. stale_group_version): mark only this
        // message failed and continue draining subsequent messages.
        await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
      } on Object catch (e, st) {
        if (_transient(e)) {
          if (e is ApiException && e.code == 'rate_limited') {
            _recordRateLimit(groupId);
          }
          if (msg.status == MessageStatus.uploading) {
            await repo.storeOutgoing(msg.withStatus(MessageStatus.pending));
          }
          return _GroupDrainResult(
            deferred: true,
            needsRetry: e is! SessionReplacedException || e.hasSession,
          );
        }
        if (e is ApiException && (e.isSessionTerminal || e.isUpdateRequired)) {
          rethrow;
        }
        if (_isPermanentMessageError(e)) {
          // Permanent per-message error: isolate to this message alone while
          // holding the per-group lock so healthy messages proceed.
          if (kDebugMode && e is! ApiException && e is! SignalProtocolException) {
            debugPrint('GroupService._drainPendingGroup(${msg.id}): $e\n$st');
          }
          if (msg.attachment != null) {
            await _markFailedIfNotCancelled(msg.id);
          } else {
            await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
          }
          continue;
        }
        rethrow;
      }
    }
    return const _GroupDrainResult();
  }

  /// Ensures a group attachment is uploaded (if needed) and encrypts + queues
  /// its envelope into `outbox` atomically with `transfer_state = done`.
  Future<void> _queueGroupAttachment(String groupId, ChatMessage msg) async {
    final attSvc = attachments;
    if (attSvc == null) {
      await repo.storeOutgoing(msg.withStatus(MessageStatus.failed));
      return;
    }
    final AttachmentRecord fresh;
    try {
      fresh = await attSvc.ensureUploadedForSend(msg.id);
    } on ApiException catch (e) {
      if (e.isSessionTerminal || e.isUpdateRequired) rethrow;
      await _markFailedIfNotCancelled(msg.id);
      return;
    }
    if (fresh.attachmentId == null ||
        fresh.transferState == AttachmentTransferState.cancelled) {
      throw AttachmentCancelledException(msg.id);
    }
    final descriptor = fresh.toDescriptor();
    final payload = PayloadCodec.groupFile(
      msg.id,
      descriptor,
      msg.sentAt,
      caption: msg.body.isEmpty ? null : msg.body,
    );
    await _encryptAndQueueGroup(
      groupId: groupId,
      payload: payload,
      messageId: msg.id,
      attachmentIds: [descriptor.id],
      persistBeforeEnqueue: (w, _) async {
        final updated = await w.t.update(
          'attachments',
          {'transfer_state': AttachmentTransferState.done.name},
          where: 'message_id = ? AND transfer_state != ?',
          whereArgs: [msg.id, AttachmentTransferState.cancelled.name],
        );
        if (updated == 0) {
          throw AttachmentCancelledException(msg.id);
        }
        await repo.saveOutgoing(w, msg.withStatus(MessageStatus.pending));
      },
    );
  }

  /// Prepares, uploads, encrypts (via sender key), and queues an E2EE
  /// attachment in [groupId]. The envelope is encrypted ONLY after `/complete`
  /// returns `attachment_id`.
  Future<String> sendGroupAttachment(
    String groupId, {
    required String sourcePath,
    required String originalName,
    required String mime,
    required AttachmentKind kind,
    String? caption,
    int? width,
    int? height,
    int? durationMs,
  }) async {
    final attSvc = attachments;
    if (attSvc == null) throw StateError('attachments not configured');
    final group = await repo.group(groupId);
    if (group == null || !group.isActiveMember) {
      throw const SendBlocked('group_not_member');
    }
    final msgId = await attSvc.prepareOutgoing(
      conversationId: Conversation.groupConversationId(groupId),
      sourcePath: sourcePath,
      originalName: originalName,
      mime: mime,
      kind: kind,
      caption: caption,
      width: width,
      height: height,
      durationMs: durationMs,
    );
    await finishGroupAttachmentSend(groupId, msgId);
    return msgId;
  }

  /// Continues uploading (if not yet committed) and then encrypts & queues an
  /// existing outgoing group attachment message without creating a duplicate row.
  ///
  /// When [manualRetry] is `true` (user tapped "Send again"), transitions a
  /// non-cancelled `failed` attachment back to `uploading` before starting.
  /// Network errors leave the message queued in [MessageStatus.pending]
  /// (without throwing) so it is uploaded and sent automatically on flush;
  /// server/storage errors mark it `failed` immediately.
  Future<void> finishGroupAttachmentSend(
    String groupId,
    String messageId, {
    bool manualRetry = false,
  }) async {
    final attSvc = attachments;
    if (attSvc == null) throw StateError('attachments not configured');
    final group = await repo.group(groupId);
    if (group == null || !group.isActiveMember) {
      throw const SendBlocked('group_not_member');
    }
    if (manualRetry) {
      if (!await attSvc.prepareForManualRetry(messageId)) return;
    }
    var transientDeferred = false;
    var sessionLost = false;
    try {
      // Upload outside the per-group send lock (matching 1:1 finishAttachmentSend)
      // so slow uploads never block texts in this or other groups or outbox flush.
      try {
        final att = await attSvc.ensureUploadedForSend(messageId);
        if (att.attachmentId == null) {
          throw StateError('attachment not committed for $messageId');
        }
      } on AttachmentDisposedException {
        transientDeferred = true;
        return;
      } on AttachmentCancelledException {
        rethrow;
      } on SessionReplacedException catch (e) {
        await _markUploadingAsPending(messageId);
        transientDeferred = true;
        if (e.hasSession && !_stopped()) onBackgroundUploadRetry?.call();
        return;
      } on NetworkException {
        await _markUploadingAsPending(messageId);
        transientDeferred = true;
        if (!_stopped()) onBackgroundUploadRetry?.call();
        return;
      } on Object catch (e) {
        if (e is ApiException && e.isUpdateRequired) {
          await _markUploadingAsPending(messageId);
          transientDeferred = true;
          return;
        }
        if (e is ApiException && e.isSessionTerminal) {
          sessionLost = true;
          rethrow;
        }
        await _markFailedIfNotCancelled(messageId);
        rethrow;
      }

      await _serialGroupSend(groupId, () async {
        final currentGroup = await repo.group(groupId);
        if (currentGroup == null || !currentGroup.isActiveMember) {
          throw const SendBlocked('group_not_member');
        }
        final msg = await repo.message(messageId);
        if (msg == null) return;
        if (msg.status == MessageStatus.sent ||
            msg.status == MessageStatus.read ||
            msg.attachment?.transferState == AttachmentTransferState.done ||
            msg.attachment?.transferState ==
                AttachmentTransferState.cancelled ||
            await repo.isInOutbox(messageId)) {
          return;
        }
        // Drain earlier unencrypted pending/uploading messages in strict seq order.
        final d = await _drainPendingGroup(groupId);
        if (!d.deferred) {
          _clearRateLimit(groupId);
        }
        // Re-read after drain so a concurrent cancel/delete or prior drain is
        // never overwritten with stale `msg` state.
        final latest = await repo.message(messageId);
        if (latest == null ||
            latest.status == MessageStatus.sent ||
            latest.status == MessageStatus.read ||
            latest.attachment?.transferState == AttachmentTransferState.done ||
            latest.attachment?.transferState ==
                AttachmentTransferState.cancelled ||
            await repo.isInOutbox(messageId)) {
          return;
        }
        if (d.deferred) {
          await repo.updateAttachmentMessageStatusIfNotCancelled(
              messageId, MessageStatus.pending);
          return;
        }
        try {
          await _queueGroupAttachment(groupId, latest);
          _clearRateLimit(groupId);
        } on AttachmentCancelledException {
          return;
        } on SendBlocked catch (b) {
          if (b.reason == 'stale_group_version') {
            await _markFailedIfNotCancelled(messageId);
            return;
          }
          rethrow;
        } on Object catch (e) {
          if (_transient(e) || (e is ApiException && e.isUpdateRequired)) {
            if (e is ApiException && e.code == 'rate_limited') {
              _recordRateLimit(groupId);
            }
            await repo.updateAttachmentMessageStatusIfNotCancelled(
                messageId, MessageStatus.pending);
            return;
          }
          if (e is ApiException && !e.isSessionTerminal) {
            await _markFailedIfNotCancelled(messageId);
            return;
          }
          if (e is SignalProtocolException) {
            await _markFailedIfNotCancelled(messageId);
            return;
          }
          if (e is ApiException && e.isSessionTerminal) sessionLost = true;
          rethrow;
        }
      });
    } finally {
      if (!_stopped() && !transientDeferred && !sessionLost) {
        onBackgroundUploadDone?.call();
      }
    }
  }

  /// Renames [groupId] (owner only) by sending an E2EE `rename` group message.
  Future<String> renameGroup(String groupId, String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) throw const SendBlocked('empty_name');
    final initial = await repo.group(groupId);
    if (initial == null || !initial.isOwner) {
      throw const SendBlocked('group_forbidden');
    }

    final convId = Conversation.groupConversationId(groupId);
    final msgId = _uuid.v7();
    final now = _now();
    final payload = PayloadCodec.rename(msgId, trimmed, now);
    await _encryptAndQueueGroup(
      groupId: groupId,
      payload: payload,
      messageId: msgId,
      requireOwner: true,
      persistBeforeEnqueue: (w, ver) async {
        await repo.updateGroupName(w, groupId, trimmed, ver);
        await repo.insertSystemMessage(
          w,
          id: msgId,
          conversationId: convId,
          body: 'renamed:$trimmed',
          sentAt: now,
        );
      },
    );
    return msgId;
  }

  /// Called by [OutboxSender] when `POST /v1/groups/{id}/messages` returns
  /// `409 stale_group_version`: syncs `/state` (which rotates the sender key
  /// if a removal/leave occurred), distributes SKDM to remaining/new devices,
  /// re-encrypts the payload and replaces the outbox entry with a fresh
  /// `client_message_id` while keeping the UI `message_id` unchanged.
  Future<bool> onStaleGroupVersion(OutboxEntry e) async {
    final groupId = e.groupId;
    if (groupId == null) return false;
    final synced = await syncGroupState(groupId);
    if (synced == null || !synced.isActiveMember) {
      await repo.finishOutbox(e, MessageStatus.failed);
      return false;
    }
    final msg = await repo.message(e.messageId);
    if (msg == null) {
      await repo.removeOutbox(e.clientMessageId);
      return false;
    }
    final isRename =
        msg.status == MessageStatus.system && msg.body.startsWith('renamed:');
    if (isRename && !synced.isOwner) {
      await repo.removeOutbox(e.clientMessageId);
      return false;
    }

    final att = msg.attachment;
    final Uint8List payload;
    final List<String> attachmentIds;
    if (isRename) {
      payload = PayloadCodec.rename(
          msg.id, msg.body.substring('renamed:'.length), msg.sentAt);
      attachmentIds = const [];
    } else if (att != null) {
      // Branch strictly on `att != null` so an attachment message can NEVER
      // degrade into a plain `group_text` (caption without file) if a prior
      // re-upload cleared `attachment_id`.
      if (attachments == null && att.attachmentId == null) {
        await repo.finishOutbox(e, MessageStatus.failed);
        return false;
      }
      final AttachmentRecord fresh;
      if (attachments != null) {
        fresh = await attachments!.ensureUploadedForSend(msg.id);
      } else {
        fresh = att;
      }
      if (fresh.attachmentId == null) {
        await repo.finishOutbox(e, MessageStatus.failed);
        return false;
      }
      final descriptor = fresh.toDescriptor();
      payload = PayloadCodec.groupFile(
        msg.id,
        descriptor,
        msg.sentAt,
        caption: msg.body.isEmpty ? null : msg.body,
      );
      attachmentIds = [descriptor.id];
    } else {
      payload = PayloadCodec.groupText(msg.id, msg.body, msg.sentAt);
      attachmentIds = const [];
    }

    try {
      await _encryptAndQueueGroup(
        groupId: groupId,
        payload: payload,
        messageId: msg.id,
        requireOwner: isRename,
        replaceOutboxClientMessageId: e.clientMessageId,
        attachmentIds: attachmentIds,
      );
      return true;
    } on SendBlocked catch (b) {
      if (b.reason == 'stale_group_version') {
        // Retryable exhaustion: rethrow so OutboxSender keeps _staleAttempts
        // and schedules retry until the entry reaches failed.
        rethrow;
      }
      if (isRename) {
        await repo.removeOutbox(e.clientMessageId);
      } else {
        await repo.finishOutbox(e, MessageStatus.failed);
      }
      return false;
    }
  }

  /// Handles a `group_message` envelope from `/v1/inbox` (or parked in `pending_envelopes`).
  /// Returns whether a new visible message was added.
  Future<bool> handleGroupMessage(
      Map<String, dynamic> env, ChatChanges changes) async {
    final envelopeId = env['envelope_id'] as String;
    final groupId = env['group_id'] as String?;
    final groupVersion = env['group_version'] as int? ?? 0;
    final senderUserId = env['sender_user_id'] as String;
    final senderDeviceId = env['sender_device_id'] as String;
    final messageId = env['message_id'] as String? ?? envelopeId;
    final version = env['version'] as int? ?? 0;
    final acceptedAtStr = env['accepted_at'] as String;
    final acceptedAt = DateTime.parse(acceptedAtStr);
    final ctB64 = env['ciphertext'] as String? ?? '';

    if (groupId == null) {
      await repo.db.transaction((t) => repo.markSeen(t, envelopeId));
      return false;
    }

    final local = await repo.group(groupId);
    if (local == null || groupVersion > local.version) {
      await syncGroupState(groupId, into: changes);
    }

    // Verify sender is a current member of groupId and senderDeviceId belongs
    // to senderUserId in group_member_devices BEFORE decoding or storing
    // undecryptable notices (prevents phantom conversations / spoofed bubbles).
    if (!await repo.isMemberDevice(
        repo.db, groupId, senderUserId, senderDeviceId)) {
      await repo.db.transaction((t) => repo.markSeen(t, envelopeId));
      return false;
    }

    final Uint8List ciphertext;
    try {
      ciphertext = base64Decode(ctB64);
    } on FormatException {
      return _storeGroupUndecryptable(
          groupId, senderUserId, envelopeId, acceptedAt, changes);
    }

    if (version != EnvelopeFormat.version || ciphertext.isEmpty) {
      return _storeGroupUndecryptable(
          groupId, senderUserId, envelopeId, acceptedAt, changes);
    }

    final result = await _tryDecryptGroupMessage(
      envelopeId: envelopeId,
      groupId: groupId,
      groupVersion: groupVersion,
      senderUserId: senderUserId,
      senderDeviceId: senderDeviceId,
      messageId: messageId,
      ciphertext: ciphertext,
      acceptedAt: acceptedAt,
      changes: changes,
      fromPending: false,
    );

    if (result == _DecryptOutcome.deferred) {
      await repo.db.transaction((t) async {
        await repo.markSeen(t, envelopeId);
        if (await repo.isBlocked(t, senderUserId)) return;
        await repo.deferGroupMessage(
          t,
          envelopeId: envelopeId,
          groupId: groupId,
          groupVersion: groupVersion,
          senderUserId: senderUserId,
          senderDeviceId: senderDeviceId,
          messageId: messageId,
          version: version,
          ciphertext: ciphertext,
          acceptedAt: acceptedAtStr,
        );
      });
      return false;
    }
    return result == _DecryptOutcome.visible;
  }

  /// Drains deferred group messages from [senderDeviceId] in [groupId] after
  /// an SKDM arrived, in exact original arrival order (`seq ASC`). Errors on
  /// one message never block the rest.
  Future<int> drainPendingGroupMessages(
      String groupId, String senderDeviceId, ChatChanges changes) async {
    final pending = await repo.pendingGroupMessages(groupId, senderDeviceId);
    return _drainPendingList(pending, changes);
  }

  /// Re-attempts decryption of all deferred `group_pending_messages` across
  /// all groups (called on inbox fetch / catch-up so nothing stays stuck after
  /// a crash or transient error). Errors on one message never block the rest.
  Future<int> drainAllPendingGroupMessages(ChatChanges changes) async {
    final pending = await repo.allPendingGroupMessages();
    return _drainPendingList(pending, changes);
  }

  Future<int> _drainPendingList(
      List<PendingGroupMessage> pending, ChatChanges changes) async {
    var visible = 0;
    for (final p in pending) {
      try {
        if (!await repo.isMemberDevice(
            repo.db, p.groupId, p.senderUserId, p.senderDeviceId)) {
          await repo.db.transaction(
              (t) => repo.deletePendingGroupMessage(t, p.envelopeId));
          continue;
        }
        final outcome = await _tryDecryptGroupMessage(
          envelopeId: p.envelopeId,
          groupId: p.groupId,
          groupVersion: p.groupVersion,
          senderUserId: p.senderUserId,
          senderDeviceId: p.senderDeviceId,
          messageId: p.messageId,
          ciphertext: p.ciphertext,
          acceptedAt: p.acceptedAt,
          changes: changes,
          fromPending: true,
        );
        if (outcome == _DecryptOutcome.visible) visible++;
      } on Object {
        // Isolate per-message failures so other pending messages still drain.
      }
    }
    return visible;
  }

  /// Drains `group_event` and `group_message` records parked in
  /// `pending_envelopes`.
  Future<int> drainParkedGroupEnvelopes(ChatChanges changes) async {
    final rows = await repo.parkedGroupEnvelopes();
    var visible = 0;
    for (final r in rows) {
      final envelopeId = r['envelope_id'] as String;
      final kind = r['kind'] as String;
      final rawJson = r['raw_json'] as String;
      final Map<String, dynamic> env;
      try {
        env = (jsonDecode(rawJson) as Map).cast<String, dynamic>();
      } on Object {
        await repo.deleteParkedEnvelope(repo.db, envelopeId);
        continue;
      }
      if (!await repo.seen(envelopeId)) {
        if (kind == 'group_event') {
          await handleGroupEvent(env, changes);
        } else if (kind == 'group_message') {
          if (await handleGroupMessage(env, changes)) visible++;
        }
      }
      await repo.deleteParkedEnvelope(repo.db, envelopeId);
    }
    return visible;
  }

  Future<_DecryptOutcome> _tryDecryptGroupMessage({
    required String envelopeId,
    required String groupId,
    required int groupVersion,
    required String senderUserId,
    required String senderDeviceId,
    required String messageId,
    required Uint8List ciphertext,
    required DateTime acceptedAt,
    required ChatChanges changes,
    required bool fromPending,
  }) async {
    final distIds = await repo.remoteSenderKeys(
        repo.db, groupId, senderUserId, senderDeviceId);
    if (distIds.isEmpty) return _DecryptOutcome.deferred;

    for (final distId in distIds) {
      var visible = false;
      AttachmentRecord? attachmentReceived;
      final localChanges = ChatChanges();
      try {
        await store.unit<Payload>((u) async {
          final plain =
              await u.decryptGroup(senderDeviceId, distId, ciphertext);
          return PayloadCodec.decode(plain);
        }, persist: (t, p) async {
          final w = ChatWriter(t, localChanges);
          await repo.markSeen(t, envelopeId);
          if (fromPending) {
            await repo.deletePendingGroupMessage(t, envelopeId);
          }
          final res = await _applyGroupPayload(
            w,
            groupId: groupId,
            groupVersion: groupVersion,
            senderUserId: senderUserId,
            senderDeviceId: senderDeviceId,
            envelopeId: envelopeId,
            payload: p,
            acceptedAt: acceptedAt,
          );
          visible = res.$1;
          attachmentReceived = res.$2;
        });
        changes.addAll(localChanges);
        if (attachmentReceived != null) {
          onAttachmentReceived?.call(attachmentReceived!);
        }
        return visible ? _DecryptOutcome.visible : _DecryptOutcome.silent;
      } on AddressMismatchException {
        // Ciphertext was encrypted under a different distribution_id; try next.
        continue;
      } on SessionNotFoundException {
        continue;
      } on SignalProtocolException {
        final stored = await _storeGroupUndecryptable(
          groupId,
          senderUserId,
          envelopeId,
          acceptedAt,
          changes,
          deletePending: fromPending,
        );
        return stored ? _DecryptOutcome.visible : _DecryptOutcome.silent;
      } on FormatException {
        final stored = await _storeGroupUndecryptable(
          groupId,
          senderUserId,
          envelopeId,
          acceptedAt,
          changes,
          deletePending: fromPending,
        );
        return stored ? _DecryptOutcome.visible : _DecryptOutcome.silent;
      }
    }
    // None of the known distribution ids matched: wait for the sender's new SKDM.
    return _DecryptOutcome.deferred;
  }

  Future<(bool, AttachmentRecord?)> _applyGroupPayload(
    ChatWriter w, {
    required String groupId,
    required int groupVersion,
    required String senderUserId,
    required String senderDeviceId,
    required String envelopeId,
    required Payload payload,
    required DateTime acceptedAt,
  }) async {
    final senderBlocked = await repo.isBlocked(w.t, senderUserId);
    // Group rename is a group state event and must be processed even from a
    // blocked user so group state never diverges. Regular messages, files,
    // unsupported and hidden payloads from a blocked sender are silently
    // dropped in the same transaction.
    if (senderBlocked && payload is! RenamePayload) {
      return (false, null);
    }
    final convId = await repo.ensureGroupConversation(w, groupId);
    switch (payload) {
      case GroupTextPayload():
        final stored = await repo.insertIncoming(
          w,
          ChatMessage(
            id: payload.id,
            conversationId: convId,
            senderUserId: senderUserId,
            outgoing: false,
            body: payload.body,
            sentAt: MessageService.sentAt(payload.ts, acceptedAt),
            status: MessageStatus.received,
          ),
        );
        return (stored, null);
      case GroupFilePayload():
        final stored = await repo.insertIncoming(
          w,
          ChatMessage(
            id: payload.id,
            conversationId: convId,
            senderUserId: senderUserId,
            outgoing: false,
            body: payload.caption ?? '',
            sentAt: MessageService.sentAt(payload.ts, acceptedAt),
            status: MessageStatus.received,
          ),
        );
        if (!stored) return (false, null);
        final d = payload.attachment;
        final record = AttachmentRecord(
          messageId: payload.id,
          conversationId: convId,
          outgoing: false,
          attachmentId: d.id,
          key: d.key,
          digest: d.digest,
          size: d.size,
          paddedSize: PayloadCodec.paddedAttachmentSize(d.size),
          ciphertextSize: PayloadCodec.expectedAttachmentCiphertextSize(d.size),
          name: d.name,
          mime: d.mime,
          kind: d.kind,
          width: d.width,
          height: d.height,
          durationMs: d.durationMs,
          transferState: AttachmentTransferState.remote,
          createdAt: _now(),
        );
        await repo.saveAttachment(w, record);
        return (true, record);
      case RenamePayload():
        // Accept rename ONLY from the current owner at groupVersion AND never
        // below the latest ownership-change version (prevents a dishonest
        // server from replaying an old rename by a former owner).
        final latestOwnerVer =
            await repo.latestOwnerChangeVersion(w.t, groupId);
        if (groupVersion < latestOwnerVer) return (false, null);
        final owner = await repo.ownerAtVersion(w.t, groupId, groupVersion);
        if (owner == null || owner != senderUserId) return (false, null);
        final gRows = await w.t.query('groups',
            columns: ['name_version'],
            where: 'group_id = ?',
            whereArgs: [groupId]);
        final currentNameVer =
            gRows.isEmpty ? 0 : (gRows.first['name_version'] as int? ?? 0);
        if (groupVersion < currentNameVer) return (false, null);
        await repo.updateGroupName(w, groupId, payload.name, groupVersion);
        await repo.insertSystemMessage(
          w,
          id: payload.id,
          conversationId: convId,
          body: 'renamed:${payload.name}',
          sentAt: MessageService.sentAt(payload.ts, acceptedAt),
        );
        return (false, null);
      case HiddenPayload():
        await repo.parkEnvelope(
          w.t,
          envelopeId,
          'group_hidden',
          jsonEncode({
            'group_id': groupId,
            'sender_user_id': senderUserId,
            'sender_device_id': senderDeviceId,
            'accepted_at': acceptedAt.toUtc().toIso8601String(),
            'payload': payload.rawJson,
          }),
        );
        return (false, null);
      case UnsupportedPayload():
        final stored = await repo.insertIncoming(
          w,
          ChatMessage(
            id: payload.id ?? envelopeId,
            conversationId: convId,
            senderUserId: senderUserId,
            outgoing: false,
            body: payload.rawJson,
            sentAt: MessageService.sentAt(payload.ts, acceptedAt),
            status: MessageStatus.unsupported,
          ),
        );
        return (stored, null);
      case TextPayload() ||
          FilePayload() ||
          ReadPayload() ||
          IgnoredPayload() ||
          GroupInvitePayload() ||
          SkdmPayload():
        return (false, null);
    }
  }

  Future<bool> _storeGroupUndecryptable(
    String groupId,
    String senderUserId,
    String envelopeId,
    DateTime acceptedAt,
    ChatChanges changes, {
    bool deletePending = false,
  }) =>
      repo.write(into: changes, (w) async {
        await repo.markSeen(w.t, envelopeId);
        if (deletePending) {
          await repo.deletePendingGroupMessage(w.t, envelopeId);
        }
        if (await repo.isBlocked(w.t, senderUserId)) {
          return false;
        }
        final convId = await repo.ensureGroupConversation(w, groupId);
        return repo.insertIncoming(
          w,
          ChatMessage(
            id: envelopeId,
            conversationId: convId,
            senderUserId: senderUserId,
            outgoing: false,
            body: '',
            sentAt: acceptedAt.toLocal(),
            status: MessageStatus.undecryptable,
          ),
        );
      });
}

enum _DecryptOutcome { visible, silent, deferred }

class _SenderKeyChanged implements Exception {
  const _SenderKeyChanged();
}

class _GroupDrainResult {
  const _GroupDrainResult({
    this.deferred = false,
    this.needsRetry = true,
    this.needsUploadMessageId,
    this.uploadingInBackground = false,
  });
  final bool deferred;
  final bool needsRetry;
  final String? needsUploadMessageId;
  final bool uploadingInBackground;
}

class _GroupPrepareStep {
  const _GroupPrepareStep.done()
      : needsRetry = false,
        uploadMessageId = null;
  const _GroupPrepareStep.retry()
      : needsRetry = true,
        uploadMessageId = null;
  const _GroupPrepareStep.upload(String this.uploadMessageId)
      : needsRetry = false;

  final bool needsRetry;
  final String? uploadMessageId;
}
