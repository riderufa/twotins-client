import 'dart:convert';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import '../../api/api_client.dart';
import '../../crypto/native/api/signal.dart' show PreKeyBundleInput;
import '../chat_repository.dart';
import '../session/session_service.dart';
import 'contact_service.dart';

/// The result of [Outgoing.queue]: queued for [contact] (possibly refreshed
/// on the way), or [held] with the status that says why not.
class QueueResult {
  const QueueResult.queued(Contact this.contact) : held = null;
  const QueueResult.held(MessageStatus this.held) : contact = null;
  final Contact? contact;

  /// [MessageStatus.blocked]: the user must confirm the contact's changed key
  /// or conflicting device first; [MessageStatus.unreachable]: the contact
  /// has no usable device right now; [MessageStatus.noPqKeys]: their device
  /// has no Kyber prekey.
  final MessageStatus? held;
  bool get queued => contact != null;
}

/// The one way out for every payload (text, read receipt, later group
/// messages): find where to send, encrypt, and in the same transaction as
/// the new session state write the caller's rows and the outbox row.
class Outgoing {
  Outgoing({
    required this.repo,
    required this.sessions,
    required this.contacts,
  });

  final ChatRepository repo;
  final SessionService sessions;
  final ContactService contacts;
  static const _uuid = Uuid();

  /// Encrypts [payload] for [contact]'s device and queues it under a new
  /// `client_message_id`; [persist] runs in the same transaction (the message
  /// row of a text, read marks of a receipt). [messageId]: the message the
  /// envelope carries, empty for service messages. Does not start sending
  /// (`OutboxSender.flush`). When the payload cannot go out now nothing is
  /// written and the result says why.
  ///
  /// Throws `SignalProtocolException` when encryption fails, and server or
  /// network errors from claiming a key bundle.
  Future<QueueResult> queue(
    Contact contact, {
    required Uint8List payload,
    required String messageId,
    bool silent = false,
    List<String> attachmentIds = const [],
    Future<void> Function(ChatWriter w)? persist,
  }) async {
    final target = await _target(contact);
    final c = target.contact;
    if (c == null) return QueueResult.held(target.held!);
    final device = c.deviceId!;
    final changes = ChatChanges();
    await sessions.encrypt(device, target.bundle, payload,
        persist: (t, ciphertext) async {
      final w = ChatWriter(t, changes);
      await persist?.call(w);
      await repo.enqueue(
          w,
          OutboxEntry(_uuid.v7(), messageId, c.userId, device, ciphertext,
              silent: silent, attachmentIds: attachmentIds));
    });
    repo.publish(changes);
    return QueueResult.queued(c);
  }

  /// Encrypts a silent 1:1 payload (such as a group SKDM) for every claimed
  /// active device of [recipientUserId] and queues it into the outbox in one
  /// transaction. Works for both contacts and non-contact group members.
  Future<bool> queueForDevices(
    String recipientUserId,
    List<ClaimedDevice> devices, {
    required Uint8List payload,
    String? skdmGroupId,
    String? skdmDistributionId,
    Future<void> Function(ChatWriter w)? persist,
  }) async {
    if (devices.isEmpty) return false;
    final targets = <(String, PreKeyBundleInput?)>[];
    for (final d in devices) {
      if (await sessions.hasSession(d.deviceId)) {
        targets.add((d.deviceId, null));
      } else {
        final b = d.bundle;
        if (b == null) return false;
        targets.add((d.deviceId, b));
      }
    }
    final changes = ChatChanges();
    await sessions.encryptMany(targets, payload, persist: (t, copies) async {
      final w = ChatWriter(t, changes);
      await persist?.call(w);
      if (copies.length == 1) {
        final (devId, ct) = copies.single;
        await repo.enqueue(
          w,
          OutboxEntry(
            _uuid.v7(),
            '',
            recipientUserId,
            devId,
            ct,
            silent: true,
            skdmGroupId: skdmGroupId,
            skdmDistributionId: skdmDistributionId,
          ),
        );
      } else {
        final encoded = Uint8List.fromList(utf8.encode(jsonEncode([
          for (final (devId, ct) in copies)
            {'device_id': devId, 'ciphertext': base64Encode(ct)},
        ])));
        await repo.enqueue(
          w,
          OutboxEntry(
            _uuid.v7(),
            '',
            recipientUserId,
            OutboxEntry.multiDeviceSentinel,
            encoded,
            silent: true,
            skdmGroupId: skdmGroupId,
            skdmDistributionId: skdmDistributionId,
          ),
        );
      }
    });
    repo.publish(changes);
    return true;
  }

  /// Finds where to send to [contact]: an existing session, or a claimed
  /// PQXDH key bundle of the contact's current device.
  ///
  /// The server hands out a bundle per active device; the client keeps one
  /// device per contact (the first, as in [ChatRepository.upsertContact])
  /// until multi-device support (Ф-27).
  ///
  /// Held results say why: [MessageStatus.blocked] when the user has to
  /// confirm something (a changed key, a conflicting device), otherwise
  /// [MessageStatus.unreachable] (no device) or [MessageStatus.noPqKeys].
  Future<_Target> _target(Contact contact) async {
    var c = contact;
    if (c.needsConfirmation) return const _Target.held(MessageStatus.blocked);
    if (c.deviceId == null) {
      return const _Target.held(MessageStatus.unreachable);
    }
    if (await sessions.hasSession(c.deviceId!)) {
      // The session runs on the key the protocol store holds for the device:
      // use it only if that is the key the user trusts.
      if (await repo.markUntrustedStoredKey(c)) {
        return const _Target.held(MessageStatus.blocked);
      }
      return _Target.ready(c, null);
    }
    final devices = await sessions.claim(c.userId);
    if (devices.isEmpty) {
      // The contact has no active device right now.
      c = (await contacts.refresh(c.userId)) ?? c;
      return _Target.held(c.needsConfirmation
          ? MessageStatus.blocked
          : MessageStatus.unreachable);
    }
    final b = devices.first;
    if (b.deviceId != c.deviceId || b.identityKey != _b64(c.identityKey)) {
      // The contact moved to another phone since the last sync.
      c = (await contacts.refresh(c.userId)) ?? c;
      if (c.needsConfirmation) {
        return const _Target.held(MessageStatus.blocked);
      }
      if (b.deviceId != c.deviceId || b.identityKey != _b64(c.identityKey)) {
        // The claim and the contact still disagree: do not guess.
        return const _Target.held(MessageStatus.unreachable);
      }
    }
    final bundle = b.bundle;
    // PQXDH needs a Kyber prekey; there is no fallback to X3DH.
    if (bundle == null) return const _Target.held(MessageStatus.noPqKeys);
    return _Target.ready(c, bundle);
  }

  /// The server refused [e]: it was encrypted for a device set the contact
  /// no longer has (e.g. they moved to another phone). The contact is
  /// re-read, then every direct envelope still queued for them (encrypted
  /// for the same device set) leaves the outbox in order: texts are held —
  /// [MessageStatus.blocked] if the user must now confirm a changed key or a
  /// conflicting device, otherwise [MessageStatus.unreachable], which is
  /// queued again automatically — and receipts are dropped.
  // TODO(Ф-27): with several devices a contact may only add one
  // (missing_device_ids, no key change): encrypt for it and resend instead
  // of holding.
  Future<void> onMismatchedDevices(OutboxEntry e) async {
    final peer = e.peer;
    if (peer == null) {
      // Not a direct envelope (group messages have their own device check):
      // a message must not stay "sending" forever.
      if (e.messageId.isEmpty) {
        await repo.dropOutboxEntry(e);
      } else {
        await repo.finishOutbox(e, MessageStatus.failed);
      }
      return;
    }
    Contact? c;
    try {
      c = await contacts.refresh(peer);
    } on ApiException catch (err) {
      if (err.isSessionTerminal) rethrow;
      c = await repo.contact(peer);
    } on NetworkException {
      // Not re-read now: the held messages are retried after the next read.
      c = await repo.contact(peer);
    }
    await repo.holdPeerOutbox(
        peer,
        (c?.needsConfirmation ?? false)
            ? MessageStatus.blocked
            : MessageStatus.unreachable);
  }
}

/// Where to send: the contact (possibly refreshed) and a claimed key bundle
/// when there is no session yet; or why the payload is held instead.
class _Target {
  const _Target.ready(Contact this.contact, this.bundle) : held = null;
  const _Target.held(MessageStatus this.held)
      : contact = null,
        bundle = null;
  final Contact? contact;
  final PreKeyBundleInput? bundle;
  final MessageStatus? held;
}

String? _b64(Uint8List? b) => b == null ? null : base64Encode(b);
