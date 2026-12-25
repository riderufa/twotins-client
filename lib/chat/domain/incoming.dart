import 'dart:convert';
import 'dart:typed_data';

import '../../crypto/native/api/signal.dart' show PreKeyMessageInfo;
import '../../crypto/signal_errors.dart';
import '../../crypto/signal_store.dart';
import '../chat_repository.dart';
import '../codec/payload_codec.dart';
import '../session/session_service.dart';
import 'contact_service.dart';
import 'message_service.dart';
import 'read_receipts.dart';

/// Opens one direct envelope and stores what it carries, together with the
/// protocol state and the dedup mark in one transaction. An envelope that
/// cannot be opened is recorded as undecryptable and never blocks the queue;
/// storage errors pass through (the envelope is not ACKed and comes again).
///
/// An envelope from a contact's device under a key the user has not
/// confirmed (a new phone, a new key for the same device, a conflicting
/// device) is not opened: it is kept whole (`deferred_envelopes`) in the
/// same transaction as the "key changed" mark, before the ACK, and opened in
/// its place in the history once the user confirms that key
/// ([drainDeferred]); if they reject it, it becomes undecryptable.
class IncomingProcessor {
  IncomingProcessor({
    required this.repo,
    required this.contacts,
    required this.sessions,
    required this.messages,
    required this.receipts,
    this.onSkdmReceived,
    this.onUnknownDirectSender,
    this.onAttachmentReceived,
  });

  final ChatRepository repo;
  final ContactService contacts;
  final SessionService sessions;
  final MessageService messages;
  final ReadReceipts receipts;

  /// Called after an incoming SKDM committed: drains deferred group messages
  /// from [senderDeviceId] in [groupId] in original arrival order.
  final Future<int> Function(
      String groupId, String senderDeviceId, ChatChanges changes)? onSkdmReceived;

  /// Called when a direct envelope arrives from a user who is not a contact
  /// and not yet known as a group member (syncs groups so non-contact SKDMs
  /// can be verified and decrypted).
  final Future<void> Function(String senderUserId)? onUnknownDirectSender;

  /// Called after a direct attachment descriptor committed (e.g. to trigger
  /// auto-download for small images).
  final void Function(AttachmentRecord attachment)? onAttachmentReceived;

  bool _preKeyUsed = false;

  /// Whether a PreKey message used a one-time prekey of this device since the
  /// last call (then prekeys should be replenished).
  bool takePreKeyUsed() {
    final used = _preKeyUsed;
    _preKeyUsed = false;
    return used;
  }

  /// Handles one direct envelope from `/v1/inbox`, adding what it changed to
  /// [changes]. Returns whether it added a visible message.
  ///
  /// [replay]: a kept envelope is opened after the user confirmed its key
  /// ([drainDeferred]): whatever it becomes takes its placeholder's place in
  /// the history, and it is never kept again (failing, it is undecryptable).
  Future<bool> handle(Map<String, dynamic> env, ChatChanges changes,
      {bool replay = false}) =>
      _handle(env, changes, replay: replay, triedContactRefresh: false);

  Future<bool> _handle(Map<String, dynamic> env, ChatChanges changes,
      {required bool replay, required bool triedContactRefresh}) async {
    final envelopeId = env['envelope_id'] as String;
    final sender = env['sender_user_id'] as String;
    final senderDevice = env['sender_device_id'] as String;
    final acceptedAt = DateTime.parse(env['accepted_at'] as String);

    var contact = await contacts.get(sender);
    if (contact != null && contact.isDeleted) {
      // Late direct envelope from a contact whose account is already marked
      // deleted: do not refresh, resurrect, or raise key warnings.
      await repo.db.transaction((t) => repo.markSeen(t, envelopeId));
      return false;
    }
    if (!replay &&
        !triedContactRefresh &&
        (contact == null || contact.deviceId != senderDevice)) {
      // Non-contact group members send SKDMs as direct envelopes; their device
      // keys come from group `/state` (`group_member_devices`), not from
      // `GET /v1/contacts/{user_id}` (which returns 403 `not_a_contact`).
      final isNonContactGroupMember =
          contact == null && await repo.isGroupMember(sender);
      if (!isNonContactGroupMember) {
        triedContactRefresh = true;
        contact = await contacts.refresh(sender);
      }
    }
    if (replay && contact == null) {
      return _undecryptable(env, const FormatException('not a contact'), null,
          changes, replay: true);
    }
    // 1:1 payloads (text, read, unsupported) are accepted only from the
    // contact's current device or from a previous device of that contact that
    // already has a stored session or identity (delayed messages from an old
    // phone after replacement). Devices in `group_member_devices` never grant
    // 1:1 privileges.
    final isContactDevice = contact != null &&
        (contact.deviceId == senderDevice ||
            await repo.isKnownDeviceForContact(sender, senderDevice));
    if (!isContactDevice) {
      if (contact != null) {
        // The device the server reported for the contact that waits for the
        // user (a conflict): a PreKey message under its key is kept until
        // they decide.
        if (!replay && contact.conflictDeviceId == senderDevice) {
          final presented = _presented(env);
          final k = contact.conflictIdentityKey;
          if (presented != null && k != null && bytesEqual(presented, k)) {
            return _defer(env, contact, presented, changes, markKey: false);
          }
        }
        // Known contact, but senderDevice is neither their current device nor
        // a previous one whose stored key matches its history: never bypass
        // contact verification via group_member_devices; record as
        // undecryptable. A previous device with another key than recorded
        // also gets a warning in the chat.
        final recorded =
            await repo.contactDeviceHistoryKey(repo.db, sender, senderDevice);
        final stored = await repo.storedIdentityKey(repo.db, senderDevice);
        return _undecryptable(
            env, const FormatException('unknown sender device'), contact,
            changes,
            replay: replay,
            keyWarning: recorded != null &&
                stored != null &&
                !bytesEqual(recorded, stored));
      }
      var groupPeerDevice = await repo.isGroupMember(sender) &&
          await repo.hasMemberDeviceForUser(sender, senderDevice);
      if (!groupPeerDevice && onUnknownDirectSender != null) {
        await onUnknownDirectSender!(sender);
        groupPeerDevice = await repo.isGroupMember(sender) &&
            await repo.hasMemberDeviceForUser(sender, senderDevice);
      }
      if (!groupPeerDevice && !replay && !triedContactRefresh) {
        // The sender was known only as a group member, so we skipped
        // contacts.refresh() above; if this device is not in
        // group_member_devices, they may have become a 1:1 contact.
        final refreshed = await contacts.refresh(sender);
        if (refreshed != null) {
          return _handle(env, changes,
              replay: replay, triedContactRefresh: true);
        }
      }
      if (!groupPeerDevice) {
        // Neither a contact nor a registered group member device: drop.
        await repo.db.transaction((t) => repo.markSeen(t, envelopeId));
        return false;
      }
    }

    try {
      final int type;
      final Uint8List body;
      try {
        (type, body) = EnvelopeFormat.open(env);
      } on Object catch (e) {
        throw DecryptFailure(e);
      }
      // A PreKey message used a one-time prekey of this device on the server,
      // whether or not it decrypts here.
      if (type == SignalStore.prekeyType) _preKeyUsed = true;
      var visible = false;
      (String, String)? skdmReceived;
      AttachmentRecord? attachmentReceived;
      final local = ChatChanges();
      await sessions.decryptWithUnit<Payload>(senderDevice, type, body,
          parse: PayloadCodec.decode, persist: (u, p) async {
        final t = u.transaction;
        final w = ChatWriter(t, local);
        // Whatever this envelope becomes takes its kept place (another
        // drain may have opened it meanwhile: then nothing is written).
        var suppressContent = false;
        if (replay) {
          final taken = await repo.takeDeferred(w, envelopeId);
          if (taken == null) throw const _AlreadyOpened();
          suppressContent = taken.receivedWhileBlocked;
        }

        // Verify inside the same transaction that the actual session identity
        // key in `identities` for `senderDevice` matches the expected key of
        // `sender` and that `senderDevice` does not belong to another user.
        final actualKey = await repo.storedIdentityKey(t, senderDevice);
        if (actualKey == null ||
            await repo.deviceBelongsToOtherUser(t, sender, senderDevice)) {
          throw _IdentityBindingMismatch(actualKey);
        }
        if (isContactDevice) {
          final c = contact!;
          final histKey =
              await repo.contactDeviceHistoryKey(t, sender, senderDevice);
          if (c.deviceId == senderDevice) {
            // Only the key the user trusts (Ф-18). The server may report a
            // new key for the same device that the user has not confirmed:
            // messages of the trusted session still open; messages over a
            // session on any other key (accepted before this rule) wait for
            // the user like a new key.
            final trusted = c.verifiedKey;
            if (trusted == null || !bytesEqual(actualKey, trusted)) {
              throw _IdentityBindingMismatch(actualKey);
            }
            if (histKey != null && !bytesEqual(actualKey, histKey)) {
              throw _IdentityBindingMismatch(actualKey);
            }
          } else {
            if (histKey == null || !bytesEqual(actualKey, histKey)) {
              throw _IdentityBindingMismatch(actualKey);
            }
          }
        }

        // If we skipped contacts.refresh() because sender is a non-contact
        // group member, but the decrypted payload is a 1:1 payload (e.g. they
        // just became a contact before syncContacts ran), roll back the
        // ratchet and markSeen, refresh the contact once, and retry.
        if (!isContactDevice &&
            contact == null &&
            !replay &&
            !triedContactRefresh &&
            (p is TextPayload ||
                p is FilePayload ||
                p is ReadPayload ||
                p is UnsupportedPayload)) {
          throw const _NeedsContactRefresh();
        }

        await repo.recordDeviceOwner(t, senderDevice, sender);
        await repo.markSeen(t, envelopeId);
        final senderBlocked =
            await repo.isBlocked(t, sender) || suppressContent;
        switch (p) {
          case SkdmPayload():
            // Accept SKDM only from a current member of p.groupId and only
            // from a device registered under that member in group_member_devices
            // whose recorded key matches the actual session identity key.
            // Processed even when the sender is blocked so group sender keys
            // stay in sync.
            if (await repo.isMemberDevice(t, p.groupId, sender, senderDevice)) {
              if (!isContactDevice) {
                final memberKey = await repo.memberDeviceKey(
                    t, p.groupId, sender, senderDevice);
                if (memberKey == null || !bytesEqual(actualKey, memberKey)) {
                  throw _IdentityBindingMismatch(actualKey);
                }
              }
              try {
                await u.processSenderKeyDistribution(
                    senderDevice, p.distributionId, p.skdm);
                await repo.recordRemoteSenderKey(
                    t, p.groupId, sender, senderDevice, p.distributionId);
                skdmReceived = (p.groupId, senderDevice);
              } on SignalProtocolException {
                // Malformed SKDM payload (e.g. non-UUID distribution_id or
                // corrupt bytes): ignore without rolling back markSeen / 1:1
                // ratchet so it cannot poison-pill the inbox.
              }
            }
          case ReadPayload():
            if (isContactDevice && !senderBlocked) {
              await receipts.apply(w, sender, p, acceptedAt);
            }
          case IgnoredPayload() ||
              GroupInvitePayload() ||
              GroupTextPayload() ||
              GroupFilePayload() ||
              RenamePayload():
            break;
          case TextPayload():
            if (isContactDevice && !senderBlocked) {
              visible = await messages.storeText(w, sender, p, acceptedAt);
            }
          case FilePayload():
            if (isContactDevice && !senderBlocked) {
              final stored = await messages.storeFile(w, sender, p, acceptedAt);
              if (stored != null) {
                visible = true;
                attachmentReceived = stored;
              }
            }
          case HiddenPayload():
            // Service/hidden payload with unknown type or version: preserve
            // the decrypted JSON and sender metadata without showing it.
            if (!senderBlocked) {
              await repo.parkEnvelope(
                  t,
                  envelopeId,
                  'direct_hidden',
                  jsonEncode({
                    'sender_user_id': sender,
                    'sender_device_id': senderDevice,
                    'accepted_at': acceptedAt.toUtc().toIso8601String(),
                    'payload': p.rawJson,
                  }));
            }
          case UnsupportedPayload():
            if (isContactDevice && !senderBlocked) {
              visible = await messages.storeUnsupported(
                  w, sender, envelopeId, p, acceptedAt);
            }
        }
      });
      changes.addAll(local);
      if (attachmentReceived != null) {
        onAttachmentReceived?.call(attachmentReceived!);
      }
      if (skdmReceived != null && onSkdmReceived != null) {
        final drained =
            await onSkdmReceived!(skdmReceived!.$1, skdmReceived!.$2, changes);
        if (drained > 0) visible = true;
      }
      return visible;
    } on _NeedsContactRefresh {
      await contacts.refresh(sender);
      return _handle(env, changes, replay: replay, triedContactRefresh: true);
    } on _AlreadyOpened {
      return false;
    } on _IdentityBindingMismatch catch (m) {
      // Transaction was rolled back: no ratchet or message state committed.
      final key = m.actualKey;
      if (contact != null &&
          !replay &&
          key != null &&
          _deferrable(contact, senderDevice, key) &&
          !await repo.deviceBelongsToOtherUser(repo.db, sender, senderDevice)) {
        // A session on a key the user has not confirmed: kept until they do.
        return _defer(env, contact, key, changes);
      }
      // For a contact, show the message as undecryptable with a warning: on
      // their current device "key changed", on another device a notice.
      if (contact != null) {
        return _undecryptable(
            env, const FormatException('identity binding mismatch'), contact,
            changes,
            replay: replay, presentedKey: key, keyWarning: true);
      }
      await repo.db.transaction((t) => repo.markSeen(t, envelopeId));
      return false;
    } on DecryptFailure catch (f) {
      if (!isContactDevice) {
        await repo.db.transaction((t) => repo.markSeen(t, envelopeId));
        return false;
      }
      final cause = f.cause;
      final presented =
          cause is UntrustedIdentityException ? cause.identityKey : null;
      if (!replay &&
          presented != null &&
          _deferrable(contact, senderDevice, presented)) {
        // A PreKey message under a key the user has not confirmed (their
        // new phone, or the server swapped the key): kept, not opened.
        return _defer(env, contact, presented, changes);
      }
      return _undecryptable(env, cause, contact, changes, replay: replay);
    }
  }

  /// Whether an envelope from [c]'s current device under [key] is kept for
  /// the user's decision: a key they neither trust nor rejected.
  static bool _deferrable(Contact c, String senderDevice, Uint8List key) {
    if (c.deviceId != senderDevice) return false;
    final trusted = c.verifiedKey;
    if (trusted != null && bytesEqual(trusted, key)) return false;
    final rejected = c.rejectedKey;
    if (rejected != null &&
        c.rejectedDeviceId == senderDevice &&
        bytesEqual(rejected, key)) {
      return false;
    }
    return true;
  }

  /// The identity key [env] presents if it is a PreKey message.
  static Uint8List? _presented(Map<String, dynamic> env) =>
      _preKeyRefs(env)?.identityKey;

  /// What [env] names if it is a PreKey message.
  static PreKeyMessageInfo? _preKeyRefs(Map<String, dynamic> env) {
    try {
      final (type, body) = EnvelopeFormat.open(env);
      return SignalStore.preKeyRefs(type, body);
    } on Object {
      return null;
    }
  }

  /// Keeps [env] from [contact] under [key] for the user's decision, in one
  /// transaction with the "key changed" mark ([markKey], for the contact's
  /// current device) and the dedup mark, before the ACK. Beyond
  /// [ChatRepository.maxDeferredPerContact] kept envelopes it is recorded as
  /// undecryptable instead (the mark is still set).
  Future<bool> _defer(Map<String, dynamic> env, Contact contact,
      Uint8List key, ChatChanges changes,
      {bool markKey = true}) async {
    final envelopeId = env['envelope_id'] as String;
    final sender = env['sender_user_id'] as String;
    final senderDevice = env['sender_device_id'] as String;
    final acceptedAt = DateTime.parse(env['accepted_at'] as String);
    final refs = _preKeyRefs(env);
    await beforeDefer?.call();
    var kept = false;
    final visible = await repo.write(into: changes, (w) async {
      await repo.markSeen(w.t, envelopeId);
      final blocked = await repo.isBlocked(w.t, sender);
      if (markKey) await repo.markKeyMismatch(w, sender, senderDevice, key);
      if (await repo.deferEnvelope(w,
          userId: sender,
          deviceId: senderDevice,
          key: key,
          env: env,
          acceptedAt: acceptedAt,
          signedPreKeyId: refs?.signedPreKeyId,
          kyberPreKeyId: refs?.kyberPreKeyId,
          preKeyId: refs?.preKeyId,
          receivedWhileBlocked: blocked)) {
        kept = true;
        return false;
      }
      if (blocked) return false;
      return messages.storeUndecryptable(w, sender, envelopeId, acceptedAt);
    });
    if (!kept) return visible;
    // The decision to keep it was made on the contact as read before this
    // transaction: if the user confirmed or rejected the key meanwhile, it
    // is settled now rather than on the next inbox run.
    final now = await repo.contact(sender);
    final waits = now != null &&
        (now.keyChanged || now.deviceConflict) &&
        !_settledFor(now, senderDevice, key);
    if (!waits) return await drainDeferred(changes, only: sender) > 0;
    return false;
  }

  static bool _settledFor(Contact c, String device, Uint8List key) =>
      (c.deviceId == device &&
          c.verifiedKey != null &&
          bytesEqual(c.verifiedKey!, key)) ||
      (c.rejectedDeviceId == device &&
          c.rejectedKey != null &&
          bytesEqual(c.rejectedKey!, key));

  /// Test hook: runs right before a kept envelope's transaction (after the
  /// decision to keep it), e.g. to commit a confirmation in between.
  Future<void> Function()? beforeDefer;

  /// Opens or gives up kept envelopes: those from the contact's device under
  /// the trusted key (the user confirmed it) are opened in order, each in its
  /// place in the history, even if another key is pending again by now.
  /// Those under the key the user rejected, of a contact that is gone, or
  /// older than [SignalStore.keptEnvelopeMaxAge] become undecryptable in
  /// their places. All others wait for the user's decision, which
  /// [ChatRepository.holdKeptQuestion] keeps asked. [only]: just this contact.
  /// Returns the number of visible messages added.
  Future<int> drainDeferred(ChatChanges changes, {String? only}) async {
    var visible = 0;
    // Too old (local time of receipt): given up whatever is pending, so the
    // prekeys they name are no longer kept for them.
    for (final d in await repo.expiredDeferred(repo.db)) {
      if (only == null || d.userId == only) await _giveUp(d, changes);
    }
    final users = only != null ? [only] : await repo.usersWithDeferred();
    for (final user in users) {
      final c = await repo.contact(user);
      for (final d in await repo.deferredFor(repo.db, user)) {
        if (c != null && d.opensFor(c)) {
          // Under a key the user confirmed: opened even if a newer key is
          // pending again meanwhile; if it does not open, undecryptable.
          if (await handle(d.envelope, changes, replay: true)) visible++;
          await _giveUp(d, changes);
        } else if (c == null || c.isDeleted || d.underRejected(c)) {
          await _giveUp(d, changes);
        }
        // Otherwise it waits for the user (holdKeptQuestion keeps it asked).
      }
      if (c != null) {
        await repo.write(
            into: changes, (w) => repo.holdKeptQuestion(w, user));
      }
    }
    return visible;
  }

  /// [d] becomes undecryptable in its place unless something took it out
  /// meanwhile (it was opened).
  Future<void> _giveUp(DeferredEnvelope d, ChatChanges changes) async {
    if (!await repo.isDeferred(repo.db, d.envelopeId)) return;
    await repo.write(into: changes, (w) async {
      if (await repo.isDeferred(w.t, d.envelopeId)) {
        await repo.deferredToUndecryptable(w, d);
      }
    });
  }

  /// Records an envelope from [contact] that could not be opened as an
  /// undecryptable message. A key other than expected ([presentedKey], or
  /// the one of an [UntrustedIdentityException]) on the contact's current
  /// device becomes "key changed"; with [keyWarning] on another device the
  /// chat gets a notice (`ChatRepository.deviceKeyMismatchNotice`).
  ///
  /// [replay]: a kept envelope that did not open after the user confirmed
  /// its key: undecryptable in its place, without new warnings.
  Future<bool> _undecryptable(Map<String, dynamic> env, Object cause,
      Contact? contact, ChatChanges changes,
      {Uint8List? presentedKey, bool keyWarning = false, bool replay = false}) {
    final envelopeId = env['envelope_id'] as String;
    final sender = env['sender_user_id'] as String;
    final senderDevice = env['sender_device_id'] as String;
    final acceptedAt = DateTime.parse(env['accepted_at'] as String);
    return repo.write(into: changes, (w) async {
      await repo.markSeen(w.t, envelopeId);
      final currentlyBlocked = await repo.isBlocked(w.t, sender);
      if (replay) {
        final taken = await repo.takeDeferred(w, envelopeId);
        if (taken == null) return false;
        if (currentlyBlocked || taken.receivedWhileBlocked) return false;
        return messages.storeUndecryptable(w, sender, envelopeId, acceptedAt);
      }
      if (currentlyBlocked) return false;
      final presented = presentedKey ??
          (cause is UntrustedIdentityException ? cause.identityKey : null);
      var warned = false;
      if (presented != null && contact!.deviceId == senderDevice) {
        // The contact's current device presented a key other than the one
        // the server reported: show "key changed" and hold sending.
        await repo.markKeyMismatch(w, sender, senderDevice, presented);
        warned = true;
      }
      final failure = switch (cause) {
        SignalInternalException() => 'internal',
        AddressMismatchException() => 'address_mismatch',
        _ => null,
      };
      if (failure != null) {
        // The fault is on this device (corrupt state or a bug), not in the
        // message: keep the original envelope so a fixed build can retry it.
        await repo.parkEnvelope(
            w.t,
            envelopeId,
            'direct_failed',
            jsonEncode({
              'error': failure,
              'error_message': (cause as SignalProtocolException).message,
              'envelope': env,
            }));
      }
      final stored =
          await messages.storeUndecryptable(w, sender, envelopeId, acceptedAt);
      if (keyWarning && !warned) {
        await repo.insertSystemMessage(w,
            // At most one notice per device and local day of receipt (the
            // server's timestamps cannot spread a flood over many days; a
            // later mismatch warns again).
            id: 'sys:device-key:$sender:$senderDevice:${_today()}',
            conversationId: Conversation.directId(sender),
            body: ChatRepository.deviceKeyMismatchNotice,
            sentAt: acceptedAt.toLocal());
      }
      return stored;
    });
  }
}

class _AlreadyOpened implements Exception {
  const _AlreadyOpened();
}

class _NeedsContactRefresh implements Exception {
  const _NeedsContactRefresh();
}

class _IdentityBindingMismatch implements Exception {
  const _IdentityBindingMismatch(this.actualKey);
  final Uint8List? actualKey;
}

/// The local date of today, `YYYY-MM-DD`.
String _today() {
  final d = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)}';
}
