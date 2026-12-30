import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:sqflite_sqlcipher/sqlite_api.dart';
import 'package:uuid/uuid.dart';

import '../crypto/signal_store.dart' show SignalStore;
import '../storage/app_db.dart' show AppDb;
import 'changes.dart';
import 'models.dart';

export 'changes.dart';
export 'models.dart';

/// A write in progress: the transaction and what it changed. Writes that must
/// commit together with Signal protocol state run inside
/// `SignalStore.unit(persist: …)`; the caller publishes [changes] with
/// [ChatRepository.publish] once the unit has committed.
class ChatWriter {
  ChatWriter(this.t, [ChatChanges? changes])
      : changes = changes ?? ChatChanges();
  final Transaction t;
  final ChatChanges changes;

  /// Set while a deferred envelope is opened: the next incoming message
  /// written takes this place in the local order (the `seq` of the
  /// envelope's placeholder) instead of a new one. Used once.
  int? reuseSeq;
}

/// Contacts, conversations, messages, the outbox and inbox bookkeeping in the
/// account database. After each committed write it publishes a [ChatChanges]
/// on [changes] that says which conversations and messages changed.
class ChatRepository {
  ChatRepository(this.db, {DateTime Function()? clock})
      : _now = clock ?? DateTime.now;
  final Database db;
  final DateTime Function() _now;

  final _changes = StreamController<ChatChanges>.broadcast();

  /// One event per committed write (never for a rolled-back one).
  Stream<ChatChanges> get changes => _changes.stream;

  void publish(ChatChanges c) {
    if (!c.isEmpty && !_changes.isClosed) _changes.add(c);
  }

  /// Runs [f] in a transaction and publishes its changes after the commit,
  /// or adds them to [into] (published later by the owner of [into]).
  Future<T> write<T>(Future<T> Function(ChatWriter w) f,
      {ChatChanges? into}) async {
    final changes = ChatChanges();
    final r = await db.transaction((t) => f(ChatWriter(t, changes)));
    if (into != null) {
      into.addAll(changes);
    } else {
      publish(changes);
    }
    return r;
  }

  Future<void> dispose() => _changes.close();

  // ------------------------------------------------------------- contacts

  Future<List<Contact>> contacts() async => [
        for (final r in await db.query('contacts', orderBy: 'display_name'))
          Contact.fromRow(r),
      ];

  Future<Contact?> contact(String userId) async {
    final r = await db.query('contacts', where: 'user_id = ?', whereArgs: [userId]);
    return r.isEmpty ? null : Contact.fromRow(r.first);
  }

  /// Stores a contact as the server returns it (`GET /v1/contacts/{id}`) and
  /// makes sure the direct conversation with them exists. The server lists
  /// every active device; the local schema keeps one device per contact, the
  /// first (oldest) one, until multi-device support (Ф-27).
  ///
  /// Trust: the first identity key seen is trusted (`verified_key`); if this
  /// device already holds a key for that device (`identities`, e.g. accepted
  /// on first use as a group member), that key is the trusted one. A later
  /// different key — a new device, or a new key for the same device — becomes
  /// the current key but not the verified one, so the chat warns and sending
  /// waits for the user (the session is not touched until they confirm).
  ///
  /// A device recorded for another person (`device_owners` and the other
  /// device tables) is never taken over here: it is kept as the contact's
  /// [Contact.deviceConflict] and the chat asks the user; only
  /// [confirmKey] moves it.
  ///
  /// A device and key the user rejected ([rejectKey]) reported again ask
  /// nothing: sending is held again ([Contact.keyRejected]). Anything else
  /// ends that hold (the rejected key stays remembered): the trusted key is
  /// back to normal, another key or device is asked about as usual. Returns
  /// true when the contact went from rejected to nothing pending (messages
  /// held for them can go out).
  ///
  /// A question with envelopes kept for it ([deferEnvelope]) is never ended
  /// by a report: [holdKeptQuestion] shows it again (only the user decides).
  Future<bool> upsertContact(Map<String, dynamic> j) => write((w) async {
        final userId = j['user_id'] as String;
        final devices = (j['devices'] as List? ?? const [])
            .cast<Map<String, dynamic>>();
        final device = devices.isEmpty ? null : devices.first;
        final deviceId = device?['device_id'] as String?;
        final key = _b64OrNull(device?['identity_key']);
        final t = w.t;
        final oldRows =
            await t.query('contacts', where: 'user_id = ?', whereArgs: [userId]);
        final old = oldRows.isEmpty ? null : Contact.fromRow(oldRows.first);
        // Once a contact deleted their account, stale syncContacts / key_change
        // snapshots must never resurrect them.
        if (old != null && old.isDeleted) return false;

        String? newDevice = old?.deviceId;
        Uint8List? newKey = old?.identityKey;
        // A conflict stays until the server reports another device or the
        // user resolves it; never cleared by a report without a device.
        String? conflictDevice = old?.conflictDeviceId;
        Uint8List? conflictKey = old?.conflictIdentityKey;
        String? conflictKind = old?.deviceConflict ?? false
            ? (old!.conflictKind ?? Contact.conflictOther)
            : null;
        final rejectedDevice = old?.rejectedDeviceId;
        final rejectedKey = old?.rejectedKey;
        var rejectedHeld = old?.rejectedHeld ?? false;
        final reported = deviceId != null && key != null;
        final rejectedAgain = reported &&
            rejectedKey != null &&
            rejectedDevice == deviceId &&
            bytesEqual(rejectedKey, key);
        if (rejectedAgain) {
          // The user said no to exactly this: keep the rest as it is, hold
          // sending.
          rejectedHeld = true;
        } else if (reported &&
            await deviceBelongsToOtherUser(t, userId, deviceId)) {
          // Recorded for someone else: keep the old device, ask the user.
          conflictDevice = deviceId;
          conflictKey = key;
          conflictKind = Contact.conflictOther;
        } else if (reported &&
            old != null &&
            old.verifiedKey == null &&
            (old.deviceConflict || old.rejectedKey != null)) {
          // No trusted key yet and a conflict was seen (or its device was
          // rejected): the next device is not trusted on first use either;
          // it waits for the user in the same place (the conflict disappears
          // only by their action).
          conflictDevice = deviceId;
          conflictKey = key;
          conflictKind = Contact.conflictUnverified;
        } else if (reported) {
          newDevice = deviceId;
          newKey = key;
          conflictDevice = null;
          conflictKey = null;
          conflictKind = null;
        }
        if (reported && !rejectedAgain) {
          // Something other than the rejected key: sending is no longer held
          // for it (normal state, or a new question).
          rejectedHeld = false;
        }
        final storedKey =
            newDevice == null ? null : await storedIdentityKey(t, newDevice);
        // First trust: the key this device already accepted for the device
        // (a session as a group member), else the reported one.
        final verified = old?.verifiedKey ??
            (newKey == null ? null : (storedKey ?? newKey));
        // The protocol store holds another key for the device than the one
        // the user trusts (e.g. a PreKey message under a changed key was
        // accepted): the server reporting the trusted key again does not end
        // that key change, so the current key stays the stored one and the
        // warning stays. A third key reported is shown as is (confirming it
        // drops the stored identity and its session).
        if (storedKey != null &&
            verified != null &&
            !bytesEqual(storedKey, verified) &&
            newKey != null &&
            bytesEqual(newKey, verified)) {
          newKey = storedKey;
        }
        // A pending question with envelopes kept under it is not replaced by
        // a report (another key or device): only the user ends it, and the
        // earliest pair is asked first. The reported one is asked about by a
        // later report once this is decided.
        if (old != null &&
            old.keyChanged &&
            await _hasKept(t, userId, old.deviceId, old.identityKey)) {
          newDevice = old.deviceId;
          newKey = old.identityKey;
        }
        if (old != null &&
            old.deviceConflict &&
            await _hasKept(
                t, userId, old.conflictDeviceId, old.conflictIdentityKey)) {
          conflictDevice = old.conflictDeviceId;
          conflictKey = old.conflictIdentityKey;
          conflictKind = old.conflictKind ?? Contact.conflictOther;
        }
        final row = {
          'display_name': j['display_name'] as String,
          'device_id': newDevice,
          'identity_key': newKey,
          'verified_key': verified,
          'conflict_device_id': conflictDevice,
          'conflict_identity_key': conflictKey,
          'conflict_kind': conflictKind,
          'rejected_held': rejectedHeld ? 1 : 0,
        };
        if (old == null) {
          await t.insert('contacts', {
            ...row,
            'user_id': userId,
            'since': j['since'] as String? ??
                DateTime.now().toUtc().toIso8601String(),
          });
        } else {
          await t.update('contacts', row,
              where: 'user_id = ?', whereArgs: [userId]);
        }
        // Ownership and device history only for a trusted key (first seen or
        // the verified one) that the protocol store agrees with. A changed key
        // enters them when the user confirms it ([confirmKey]).
        if (reported &&
            conflictDevice == null &&
            newDevice == deviceId &&
            verified != null &&
            bytesEqual(verified, key) &&
            (storedKey == null || bytesEqual(storedKey, key))) {
          await _recordContactDevice(t, userId, deviceId, key);
        }
        await ensureDirect(w, userId);
        await holdKeptQuestion(w, userId);
        // The list shows the contact's name and key state.
        w.changes.list |= old == null;
        w.changes.conversation(Conversation.directId(userId));
        if (old == null || !old.keyRejected || rejectedHeld) return false;
        final now = await t.query('contacts',
            where: 'user_id = ?', whereArgs: [userId]);
        return !Contact.fromRow(now.first).needsConfirmation;
      });

  /// Whether envelopes are kept for [userId] under [deviceId] / [key].
  Future<bool> _hasKept(Transaction t, String userId, String? deviceId,
          Uint8List? key) async =>
      deviceId != null &&
      key != null &&
      (await t.rawQuery(
              'SELECT 1 FROM deferred_envelopes WHERE user_id = ? '
              'AND device_id = ? AND identity_key = ? LIMIT 1',
              [userId, deviceId, key]))
          .isNotEmpty;

  Future<void> _recordContactDevice(Transaction t, String userId,
      String deviceId, Uint8List key) async {
    await recordDeviceOwner(t, deviceId, userId);
    await t.insert(
      'contact_devices',
      {
        'user_id': userId,
        'device_id': deviceId,
        'identity_key': key,
        'first_seen': _now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// Marks [userId] as permanently deleted in the same transaction as failing
  /// all unsent direct outgoing messages/attachments to them, removing their
  /// queued direct outbox entries, and retiring any deferred envelopes.
  ///
  /// Idempotent: repeating for an already-deleted contact is safe; returns
  /// `false` if [userId] is not a known contact.
  Future<bool> markContactDeleted(ChatWriter w, String userId) async {
    final t = w.t;
    final rows =
        await t.query('contacts', where: 'user_id = ?', whereArgs: [userId]);
    if (rows.isEmpty) return false;

    final nowMs = _now().millisecondsSinceEpoch;
    await t.rawUpdate(
      'UPDATE contacts SET '
      'deleted_at = COALESCE(deleted_at, ?), '
      'device_id = NULL, '
      'conflict_device_id = NULL, '
      'conflict_identity_key = NULL, '
      'conflict_kind = NULL, '
      'rejected_held = 0 '
      'WHERE user_id = ?',
      [nowMs, userId],
    );

    // Drop any queued direct / SKDM outbox rows to this peer so they are never
    // retried.
    await t.delete('outbox',
        where: 'peer = ? AND group_id IS NULL', whereArgs: [userId]);

    final convId = Conversation.directId(userId);
    final unsentStatuses = [
      MessageStatus.uploading.name,
      MessageStatus.pending.name,
      MessageStatus.blocked.name,
      MessageStatus.unreachable.name,
      MessageStatus.noPqKeys.name,
    ];
    final marks = List.filled(unsentStatuses.length, '?').join(',');
    final pendingRows = await t.query(
      'messages',
      columns: ['id'],
      where: 'conversation_id = ? AND outgoing = 1 AND status IN ($marks)',
      whereArgs: [convId, ...unsentStatuses],
    );
    if (pendingRows.isNotEmpty) {
      await t.rawUpdate(
        'UPDATE messages SET status = ? '
        'WHERE conversation_id = ? AND outgoing = 1 AND status IN ($marks)',
        [MessageStatus.failed.name, convId, ...unsentStatuses],
      );
      final updatedIds = [for (final r in pendingRows) r['id'] as String];
      for (final id in updatedIds) {
        w.changes.message(convId, id);
      }
      await _lastChanged(w, convId, updatedIds);
    }

    // Fail any in-flight outgoing attachments in this direct chat.
    await t.rawUpdate(
      'UPDATE attachments SET transfer_state = ?, error_code = ? '
      'WHERE conversation_id = ? AND outgoing = 1 '
      'AND transfer_state IN (?, ?, ?, ?)',
      [
        AttachmentTransferState.failed.name,
        'account_deleted',
        convId,
        AttachmentTransferState.preparing.name,
        AttachmentTransferState.uploading.name,
        AttachmentTransferState.uploaded.name,
        AttachmentTransferState.committed.name,
      ],
    );

    // Give up any envelopes kept under an unconfirmed key for this peer so no
    // confirmation notice remains stuck in the chat.
    for (final d in await deferredFor(t, userId)) {
      await deferredToUndecryptable(w, d);
    }

    w.changes.list = true;
    w.changes.conversation(convId);
    return true;
  }

  /// The contact's current device presented [presentedKey], which is not the
  /// key the server reported for it: record it as the contact's current key so
  /// the chat shows "key changed" and sending is held until the user confirms.
  /// Nothing changes if the presented key is the one the user already trusts
  /// or the one they rejected for this device; any other key ends a held
  /// rejection (a new question; the rejected key stays remembered). A key
  /// change already pending with envelopes kept under it is not replaced:
  /// the new key waits its turn ([holdKeptQuestion]), so confirming it can
  /// never drop the pending key's session before its envelopes are decided.
  Future<bool> markKeyMismatch(ChatWriter w, String userId, String deviceId,
      Uint8List presentedKey) async {
    final n = await w.t.rawUpdate(
        'UPDATE contacts SET identity_key = ?, rejected_held = 0 '
        'WHERE user_id = ? AND device_id = ? AND deleted_at IS NULL '
        'AND (verified_key IS NULL OR verified_key != ?) '
        'AND (identity_key IS NULL OR identity_key != ?) '
        'AND NOT (rejected_key IS NOT NULL AND rejected_device_id = ? '
        'AND rejected_key = ?) '
        'AND NOT (identity_key IS NOT NULL AND verified_key IS NOT NULL '
        'AND identity_key != verified_key AND EXISTS ('
        'SELECT 1 FROM deferred_envelopes d WHERE d.user_id = contacts.user_id '
        'AND d.device_id = contacts.device_id '
        'AND d.identity_key = contacts.identity_key))',
        [
          presentedKey,
          userId,
          deviceId,
          presentedKey,
          presentedKey,
          deviceId,
          presentedKey,
        ]);
    if (n > 0) w.changes.conversation(Conversation.directId(userId));
    return n > 0;
  }

  /// The user accepted the contact's current key, or — when the contact has
  /// a [Contact.deviceConflict] — the device the server reported for them.
  ///
  /// A conflicting device is moved to this contact only here, by the user's
  /// explicit action: its owner record, its history rows and group device
  /// rows of other people are removed, another contact using it loses it
  /// (that chat then holds messages until the server reports a device for
  /// them again), and sender keys recorded for it under other people are
  /// forgotten.
  ///
  /// [seen] is the contact as the user saw it when confirming: nothing
  /// changes (returns false) if the stored device, key, conflict or
  /// rejection differs from it ([Contact.sameTrustState]), so the server
  /// cannot swap what the user's tap confirms. In the same transaction a
  /// stale protocol identity of the contact's (new) current device and its
  /// session are dropped, so nothing is encrypted for the previous key of
  /// that device afterwards.
  ///
  /// A rejected key ([rejectKey]) with nothing else pending is confirmed
  /// like a pending one (the user verified it after all). The key confirmed
  /// is always [Contact.pendingKey] of [seen], else its trusted key.
  ///
  /// [verify]: the user compared the safety number of that key; it is
  /// marked verified ([Contact.verifiedAt]) in the same transaction.
  /// Otherwise a new trusted key is not verified (the database clears
  /// `verified_at` whenever `verified_key` changes).
  Future<bool> confirmKey(String userId,
          {required Contact seen, bool verify = false}) =>
      write((w) async {
        final t = w.t;
        Future<Contact?> read() async {
          final rows = await t.query('contacts',
              where: 'user_id = ?', whereArgs: [userId]);
          return rows.isEmpty ? null : Contact.fromRow(rows.first);
        }

        var c = await read();
        if (c == null || !c.sameTrustState(seen)) return false;
        if (verify && c.shownKey == null) return false;
        if (c.deviceConflict &&
            !c.conflictOtherUser &&
            await deviceBelongsToOtherUser(t, userId, c.conflictDeviceId!)) {
          // Shown as "one more device", but meanwhile recorded for someone
          // else (e.g. a group sync): the user agreed to the milder text, so
          // nothing is confirmed; the chat shows the conflict as it is now.
          await t.update('contacts', {'conflict_kind': Contact.conflictOther},
              where: 'user_id = ?', whereArgs: [userId]);
          w.changes.conversation(Conversation.directId(userId));
          return false;
        }
        if (c.keyRejected && !c.deviceConflict && !c.keyChanged) {
          // Verifying a rejected key: it becomes the pending one again (a
          // conflict if its device is on record for someone else), then is
          // confirmed below.
          final d = c.rejectedDeviceId!;
          final k = c.rejectedKey!;
          await t.update(
              'contacts',
              await deviceBelongsToOtherUser(t, userId, d) ||
                      c.verifiedKey == null
                  ? {
                      'conflict_device_id': d,
                      'conflict_identity_key': k,
                      'conflict_kind': c.verifiedKey == null &&
                              !await deviceBelongsToOtherUser(t, userId, d)
                          ? Contact.conflictUnverified
                          : Contact.conflictOther,
                    }
                  : {'device_id': d, 'identity_key': k},
              where: 'user_id = ?',
              whereArgs: [userId]);
          c = (await read())!;
        }
        // Sending is no longer held for a rejection; the rejected key is
        // forgotten only when it is the one confirmed now.
        final confirming = c.pendingKey ?? c.verifiedKey;
        final rejected = c.rejectedKey;
        await t.update(
            'contacts',
            {
              'rejected_held': 0,
              if (rejected != null &&
                  confirming != null &&
                  bytesEqual(rejected, confirming)) ...{
                'rejected_device_id': null,
                'rejected_key': null,
              },
            },
            where: 'user_id = ?',
            whereArgs: [userId]);
        String? device;
        Uint8List? key;
        // Other contacts that lose the moved device: their kept questions
        // are raised once the device is recorded for this contact.
        final losers = <String>[];
        if (c.deviceConflict && c.conflictIdentityKey != null) {
          final d = c.conflictDeviceId!;
          final k = c.conflictIdentityKey!;
          // Groups where this device got this account's sender key as
          // another member's device: rotate it (like a removed member), so
          // the device cannot read later messages under that attribution.
          // Also the groups of the people it was recorded for: a server that
          // delivered the sender key but reported a failure leaves no
          // group_skdm_sent row.
          final formerOwners = <String>{
            for (final r in await t.query('device_owners',
                columns: ['user_id'],
                where: 'device_id = ? AND user_id != ?',
                whereArgs: [d, userId]))
              r['user_id'] as String,
            for (final r in await t.query('contacts',
                columns: ['user_id'],
                where: 'device_id = ? AND user_id != ?',
                whereArgs: [d, userId]))
              r['user_id'] as String,
          };
          final groups = <String>{
            for (final o in formerOwners)
              for (final r in await t.query('group_members',
                  columns: ['group_id'],
                  where: 'user_id = ?',
                  whereArgs: [o]))
                r['group_id'] as String,
            for (final r in await t.query('group_member_devices',
                columns: ['group_id'],
                where: 'device_id = ? AND user_id != ?',
                whereArgs: [d, userId]))
              r['group_id'] as String,
            for (final r in await t.query('group_skdm_sent',
                columns: ['group_id'],
                where: 'recipient_device_id = ? AND recipient_user_id != ?',
                whereArgs: [d, userId]))
              r['group_id'] as String,
          };
          for (final g in groups) {
            await invalidateOwnSenderKey(t, g);
          }
          await t.delete('device_owners',
              where: 'device_id = ? AND user_id != ?', whereArgs: [d, userId]);
          await t.delete('contact_devices',
              where: 'device_id = ? AND user_id != ?', whereArgs: [d, userId]);
          await t.delete('group_member_devices',
              where: 'device_id = ? AND user_id != ?', whereArgs: [d, userId]);
          await t.delete('group_remote_sender_keys',
              where: 'sender_device_id = ? AND sender_user_id != ?',
              whereArgs: [d, userId]);
          for (final r in await t.query('contacts',
              columns: ['user_id'],
              where: 'device_id = ? AND user_id != ?',
              whereArgs: [d, userId])) {
            final other = r['user_id'] as String;
            await t.update('contacts', {'device_id': null},
                where: 'user_id = ?', whereArgs: [other]);
            losers.add(other);
            w.changes.conversation(Conversation.directId(other));
          }
          await t.update(
              'contacts',
              {
                'device_id': d,
                'identity_key': k,
                'verified_key': k,
                'conflict_device_id': null,
                'conflict_identity_key': null,
                'conflict_kind': null,
              },
              where: 'user_id = ?',
              whereArgs: [userId]);
          await t.delete('contact_devices',
              where: 'user_id = ? AND device_id = ?', whereArgs: [userId, d]);
          await _recordContactDevice(t, userId, d, k);
          (device, key) = (d, k);
        } else {
          await t.rawUpdate(
              'UPDATE contacts SET verified_key = identity_key WHERE user_id = ?',
              [userId]);
          final devId = c.deviceId;
          final current = c.identityKey;
          if (devId != null &&
              current != null &&
              !await deviceBelongsToOtherUser(t, userId, devId)) {
            await t.delete('contact_devices',
                where: 'user_id = ? AND device_id = ?',
                whereArgs: [userId, devId]);
            await _recordContactDevice(t, userId, devId, current);
            (device, key) = (devId, current);
          }
        }
        if (device != null && key != null) {
          await SignalStore.resetIdentity(t, device, key);
        }
        if (verify) {
          // After the key update: the trigger has cleared the old mark.
          await t.update(
              'contacts', {'verified_at': _now().millisecondsSinceEpoch},
              where: 'user_id = ?', whereArgs: [userId]);
        }
        // Envelopes kept under yet another device or key: the next question.
        await holdKeptQuestion(w, userId);
        for (final other in losers) {
          await holdKeptQuestion(w, other);
        }
        w.changes.conversation(Conversation.directId(userId));
        return true;
      });

  /// The user does not trust the key or device waiting for their decision
  /// ("Don't trust"): with a [Contact.deviceConflict] the contact keeps their
  /// previous device; with a changed key the current key goes back to the
  /// trusted one (and the device to the one recorded with it). The rejected
  /// device and key are remembered, so the server reporting them again asks
  /// nothing ([upsertContact]); sending stays held until the server reports
  /// the trusted key again or the user verifies the rejected one.
  ///
  /// In the same transaction: a protocol identity other than the trusted
  /// key stored for the rejected or restored device is dropped with its
  /// session, and envelopes kept under the rejected device and key become
  /// undecryptable in their places (any kept under another pair are the next
  /// question, [holdKeptQuestion]). [seen] as in [confirmKey]; returns false
  /// (nothing changes) if the contact differs from it or nothing is pending.
  Future<bool> rejectKey(String userId, {required Contact seen}) =>
      write((w) async {
        final t = w.t;
        final rows = await t.query('contacts',
            where: 'user_id = ?', whereArgs: [userId]);
        if (rows.isEmpty) return false;
        final c = Contact.fromRow(rows.first);
        if (!c.sameTrustState(seen)) return false;
        if (c.deviceConflict) {
          await t.update(
              'contacts',
              {
                'conflict_device_id': null,
                'conflict_identity_key': null,
                'conflict_kind': null,
                'rejected_device_id': c.conflictDeviceId,
                'rejected_key': c.conflictIdentityKey,
                'rejected_held': 1,
              },
              where: 'user_id = ?',
              whereArgs: [userId]);
        } else if (c.keyChanged) {
          final trusted = c.verifiedKey!;
          // The device that had the trusted key (a new phone was rejected),
          // else the current one (a new key for the same device).
          final back = await t.query('contact_devices',
              columns: ['device_id'],
              where: 'user_id = ? AND identity_key = ?',
              whereArgs: [userId, trusted],
              orderBy: 'first_seen DESC',
              limit: 1);
          final restored =
              back.isEmpty ? c.deviceId : back.first['device_id'] as String;
          await t.update(
              'contacts',
              {
                'device_id': restored,
                'identity_key': trusted,
                'rejected_device_id': c.deviceId,
                'rejected_key': c.identityKey,
                'rejected_held': 1,
              },
              where: 'user_id = ?',
              whereArgs: [userId]);
          for (final d in {c.deviceId, restored}) {
            if (d != null) await SignalStore.resetIdentity(t, d, trusted);
          }
        } else {
          return false;
        }
        final now = Contact.fromRow((await t.query('contacts',
                where: 'user_id = ?', whereArgs: [userId]))
            .first);
        // Kept envelopes under the rejected device and key are given up; any
        // under another device or key are the next question.
        for (final d in await deferredFor(t, userId)) {
          if (d.underRejected(now)) await deferredToUndecryptable(w, d);
        }
        await holdKeptQuestion(w, userId);
        w.changes.conversation(Conversation.directId(userId));
        return true;
      });

  // ------------------------------------------------------------- deferred

  /// At most this many envelopes are kept per contact under a key the user
  /// has not confirmed; later ones are recorded as undecryptable at once.
  static const maxDeferredPerContact = 500;

  static const _uuid = Uuid();

  /// Envelopes are kept for [userId] under a device and key that the
  /// trusted state does not open (and the user did not reject): only the
  /// user ends that question, never a report of the server. When nothing is
  /// pending, the first such pair (by place in the history) is shown again
  /// as the pending one: the contact's current device with a changed key,
  /// or a device conflict when the device is on record for someone else or
  /// the contact has no trusted key. With a question already pending nothing
  /// changes; the remaining pairs wait for later.
  Future<void> holdKeptQuestion(ChatWriter w, String userId) async {
    final t = w.t;
    final rows =
        await t.query('contacts', where: 'user_id = ?', whereArgs: [userId]);
    if (rows.isEmpty) return;
    final c = Contact.fromRow(rows.first);
    if (c.isDeleted || c.keyChanged || c.deviceConflict) return;
    for (final d in await deferredFor(t, userId)) {
      if (d.opensFor(c) || d.underRejected(c)) continue;
      final dev = d.deviceId;
      final key = d.identityKey;
      final other = await deviceBelongsToOtherUser(t, userId, dev);
      // Another device under the trusted key would not show as a changed
      // key: it is asked about as a device ("new unverified device").
      final sameKeyOtherDevice = dev != c.deviceId &&
          c.verifiedKey != null &&
          bytesEqual(c.verifiedKey!, key);
      await t.update(
          'contacts',
          other || c.verifiedKey == null || sameKeyOtherDevice
              ? {
                  'conflict_device_id': dev,
                  'conflict_identity_key': key,
                  'conflict_kind': other
                      ? Contact.conflictOther
                      : sameKeyOtherDevice
                          ? Contact.conflictSameKey
                          : Contact.conflictUnverified,
                  'rejected_held': 0,
                }
              : {'device_id': dev, 'identity_key': key, 'rejected_held': 0},
          where: 'user_id = ?',
          whereArgs: [userId]);
      w.changes.conversation(Conversation.directId(userId));
      return;
    }
  }

  /// Kept envelopes received (local time) before [SignalStore.keptEnvelopeMaxAge]
  /// ago.
  Future<List<DeferredEnvelope>> expiredDeferred(DatabaseExecutor ex) async {
    final since =
        _now().subtract(SignalStore.keptEnvelopeMaxAge).millisecondsSinceEpoch;
    return [
      for (final r in await ex.rawQuery(
          'SELECT d.*, m.seq AS seq FROM deferred_envelopes d '
          'JOIN messages m ON m.id = d.message_id '
          'WHERE d.created_at < ? ORDER BY m.seq',
          [since]))
        DeferredEnvelope.fromRow(r),
    ];
  }

  /// Keeps [env] (an inbox record from [userId]'s [deviceId], under [key],
  /// which the user has not confirmed) until the user decides, with a
  /// hidden placeholder message that holds its place in the history. Returns
  /// false (nothing written) when [maxDeferredPerContact] are kept already.
  ///
  /// The placeholder's id is random and local (`deferred:<uuid>`): the sender
  /// chooses the ids of their messages, so an id derived from the envelope
  /// could be taken in advance. A redelivered envelope is recognized by its
  /// `deferred_envelopes` row. [signedPreKeyId] / [kyberPreKeyId] /
  /// [preKeyId]: this device's prekeys a kept PreKey message names (kept
  /// while it is, see [SignalStore.deleteRetiredKeys]).
  Future<bool> deferEnvelope(ChatWriter w,
      {required String userId,
      required String deviceId,
      required Uint8List key,
      required Map<String, dynamic> env,
      required DateTime acceptedAt,
      int? signedPreKeyId,
      int? kyberPreKeyId,
      int? preKeyId,
      bool receivedWhileBlocked = false}) async {
    final t = w.t;
    final envelopeId = env['envelope_id'] as String;
    if (await isDeferred(t, envelopeId)) return true; // redelivered
    final n = (await t.rawQuery(
            'SELECT COUNT(*) AS n FROM deferred_envelopes WHERE user_id = ?',
            [userId]))
        .first['n'] as int;
    if (n >= maxDeferredPerContact) return false;
    final messageId = 'deferred:${_uuid.v4()}';
    final conversation = await ensureDirect(w, userId);
    await t.insert(
        'messages',
        ChatMessage(
          id: messageId,
          conversationId: conversation,
          senderUserId: userId,
          outgoing: false,
          body: '',
          sentAt: acceptedAt.toLocal(),
          status: MessageStatus.deferred,
        ).toRow());
    await t.insert('deferred_envelopes', {
      'envelope_id': envelopeId,
      'user_id': userId,
      'device_id': deviceId,
      'identity_key': key,
      'message_id': messageId,
      'raw_json': jsonEncode(env),
      'created_at': _now().millisecondsSinceEpoch,
      'signed_prekey_id': signedPreKeyId,
      'kyber_prekey_id': kyberPreKeyId,
      'prekey_id': preKeyId,
      'received_while_blocked': receivedWhileBlocked ? 1 : 0,
    });
    if (!receivedWhileBlocked) {
      w.changes.conversation(conversation);
    }
    return true;
  }

  /// Contacts with kept envelopes.
  Future<List<String>> usersWithDeferred() async => [
        for (final r in await db.rawQuery(
            'SELECT DISTINCT user_id FROM deferred_envelopes'))
          r['user_id'] as String,
      ];

  /// The envelopes kept for [userId], in their order in the history.
  Future<List<DeferredEnvelope>> deferredFor(
          DatabaseExecutor ex, String userId) async =>
      [
        for (final r in await ex.rawQuery(
            'SELECT d.*, m.seq AS seq FROM deferred_envelopes d '
            'JOIN messages m ON m.id = d.message_id '
            'WHERE d.user_id = ? ORDER BY m.seq',
            [userId]))
          DeferredEnvelope.fromRow(r),
      ];

  /// Whether [envelopeId] is still kept.
  Future<bool> isDeferred(DatabaseExecutor ex, String envelopeId) async =>
      (await ex.query('deferred_envelopes',
              columns: ['envelope_id'],
              where: 'envelope_id = ?',
              whereArgs: [envelopeId]))
          .isNotEmpty;

  /// Takes a kept envelope out while it is opened in [w]'s transaction: the
  /// next incoming message written there gets its place
  /// ([ChatWriter.reuseSeq]). Returns `null` if it is not kept (any more).
  Future<({bool receivedWhileBlocked})?> takeDeferred(
      ChatWriter w, String envelopeId) async {
    final t = w.t;
    final rows = await t.rawQuery(
        'SELECT d.message_id AS message_id, '
        'd.received_while_blocked AS received_while_blocked, '
        'm.seq AS seq, m.conversation_id AS conversation_id '
        'FROM deferred_envelopes d '
        'JOIN messages m ON m.id = d.message_id WHERE d.envelope_id = ?',
        [envelopeId]);
    if (rows.isEmpty) return null;
    await t.delete('deferred_envelopes',
        where: 'envelope_id = ?', whereArgs: [envelopeId]);
    await t.delete('messages',
        where: 'id = ?', whereArgs: [rows.first['message_id']]);
    final receivedWhileBlocked =
        (rows.first['received_while_blocked'] as int? ?? 0) != 0;
    w.reuseSeq = rows.first['seq'] as int;
    if (!receivedWhileBlocked) {
      w.changes.conversation(rows.first['conversation_id'] as String);
    }
    return (receivedWhileBlocked: receivedWhileBlocked);
  }

  /// A kept envelope is given up: it stays in its place as an undecryptable
  /// message, unless it arrived while the sender was blocked (or the sender is
  /// currently blocked), in which case it disappears without a trace.
  Future<void> deferredToUndecryptable(
      ChatWriter w, DeferredEnvelope d) async {
    if (d.receivedWhileBlocked || await isBlocked(w.t, d.userId)) {
      await deleteDeferredPlaceholder(w, d);
      return;
    }
    final t = w.t;
    await t.delete('deferred_envelopes',
        where: 'envelope_id = ?', whereArgs: [d.envelopeId]);
    final conversation = Conversation.directId(d.userId);
    final exists = await t.query('messages',
        columns: ['id'], where: 'id = ?', whereArgs: [d.envelopeId]);
    if (exists.isEmpty) {
      await t.update(
          'messages',
          {'id': d.envelopeId, 'status': MessageStatus.undecryptable.name},
          where: 'id = ?',
          whereArgs: [d.messageId]);
      w.changes.message(conversation, d.envelopeId);
    } else {
      await t.delete('messages', where: 'id = ?', whereArgs: [d.messageId]);
    }
    w.changes.conversation(conversation);
    await _touch(w, conversation, activity: false);
  }

  /// Deletes a kept envelope and its hidden placeholder without writing an
  /// undecryptable row (used when the sender is blocked).
  Future<void> deleteDeferredPlaceholder(
      ChatWriter w, DeferredEnvelope d) async {
    await w.t.delete('deferred_envelopes',
        where: 'envelope_id = ?', whereArgs: [d.envelopeId]);
    await w.t.delete('messages', where: 'id = ?', whereArgs: [d.messageId]);
    if (!d.receivedWhileBlocked) {
      w.changes.conversation(Conversation.directId(d.userId));
    }
  }

  // ------------------------------------------------------------- conversations

  /// Creates the direct conversation with [peer] unless it exists. Returns
  /// its id.
  Future<String> ensureDirect(ChatWriter w, String peer) async {
    final id = Conversation.directId(peer);
    final n = await w.t.rawInsert(
        'INSERT OR IGNORE INTO conversations '
        '(id, kind, peer_user_id, unread_count, created_at) VALUES (?, ?, ?, 0, ?)',
        [id, ConversationKind.direct.name, peer, _now().millisecondsSinceEpoch]);
    if (n > 0) {
      w.changes.list = true;
      w.changes.conversation(id);
    }
    return id;
  }

  /// Conversation rows joined with the contact (direct) or group, and the
  /// latest message, in one query. Direct conversations are listed only while
  /// the peer is a contact; group conversations are listed while the group row
  /// exists.
  static final _summarySql = '''
    SELECT c.id AS c_id, c.kind AS c_kind, c.peer_user_id AS c_peer_user_id,
           c.group_id AS c_group_id,
           c.last_message_id AS c_last_message_id,
           c.last_activity AS c_last_activity, c.unread_count AS c_unread_count,
           c.muted_until AS c_muted_until, c.pinned_at AS c_pinned_at,
           ${[for (final k in Contact.columns) 'ct.$k AS ct_$k'].join(', ')},
           g.group_id AS g_group_id, g.name AS g_name,
           g.name_version AS g_name_version, g.version AS g_version,
           g.owner_id AS g_owner_id, g.closed AS g_closed,
           g.my_role AS g_my_role, g.my_joined_version AS g_my_joined_version,
           g.state_cursor AS g_state_cursor,
           g.my_distribution_id AS g_my_distribution_id,
           m.seq AS m_seq, m.id AS m_id, m.conversation_id AS m_conversation_id,
           m.sender_user_id AS m_sender_user_id, m.outgoing AS m_outgoing,
           m.body AS m_body, m.sent_at AS m_sent_at, m.status AS m_status,
           m.read_at AS m_read_at, m.undelivered_count AS m_undelivered_count,
           (SELECT COUNT(*) FROM deferred_envelopes d
             WHERE c.kind = 'direct' AND d.user_id = c.peer_user_id
               AND d.received_while_blocked = 0)
             AS x_deferred,
           CASE WHEN b.user_id IS NOT NULL THEN 1 ELSE 0 END AS x_blocked
    FROM conversations c
    LEFT JOIN contacts ct ON c.kind = 'direct' AND ct.user_id = c.peer_user_id
    LEFT JOIN blocked_users b ON c.kind = 'direct' AND b.user_id = c.peer_user_id
    LEFT JOIN groups g ON c.kind = 'group' AND g.group_id = c.group_id
    LEFT JOIN messages m ON m.id = c.last_message_id
    WHERE ((c.kind = 'direct' AND ct.user_id IS NOT NULL)
       OR (c.kind = 'group' AND g.group_id IS NOT NULL))''';

  static ChatSummary _summary(Map<String, Object?> r) {
    Map<String, Object?> cols(String prefix) => {
          for (final e in r.entries)
            if (e.key.startsWith(prefix)) e.key.substring(prefix.length): e.value,
        };
    return ChatSummary(
      Conversation.fromRow(cols('c_')),
      r['ct_user_id'] == null ? null : Contact.fromRow(cols('ct_')),
      r['m_id'] == null ? null : ChatMessage.fromRow(cols('m_')),
      group: r['g_group_id'] == null ? null : GroupInfo.fromRow(cols('g_')),
      deferredCount: r['x_deferred'] as int? ?? 0,
      isBlocked: (r['x_blocked'] as int? ?? 0) != 0,
    );
  }

  /// The chat list in [ChatSummary.compare] order: one query (+ batch
  /// attachment lookup when any latest message has one).
  Future<List<ChatSummary>> chats() async {
    final rows = [for (final r in await db.rawQuery(_summarySql)) _summary(r)]
      ..sort(ChatSummary.compare);
    return _hydrateSummaries(rows);
  }

  /// The chat list entries of [ids] that exist (and are listed), unordered.
  Future<List<ChatSummary>> chatsByIds(Iterable<String> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return const [];
    final out = <ChatSummary>[];
    for (var i = 0; i < list.length; i += _sqlChunk) {
      final chunk = list.sublist(i, (i + _sqlChunk).clamp(0, list.length));
      final marks = List.filled(chunk.length, '?').join(',');
      out.addAll([
        for (final r in await db.rawQuery(
            '$_summarySql AND c.id IN ($marks)', chunk))
          _summary(r),
      ]);
    }
    return _hydrateSummaries(out);
  }

  Future<List<ChatSummary>> _hydrateSummaries(List<ChatSummary> list) async {
    final ids = [
      for (final s in list)
        if (s.last != null) s.last!.id,
    ];
    if (ids.isEmpty) return list;
    final atts = await attachmentsByMessageIds(ids);
    if (atts.isEmpty) return list;
    return [
      for (final s in list)
        if (s.last != null && atts.containsKey(s.last!.id))
          ChatSummary(
            s.conversation,
            s.contact,
            s.last!.withAttachment(atts[s.last!.id]),
            group: s.group,
            deferredCount: s.deferredCount,
            isBlocked: s.isBlocked,
          )
        else
          s,
    ];
  }

  Future<ChatSummary?> chat(String conversationId) async =>
      (await chatsByIds([conversationId])).firstOrNull;

  /// Recomputes the denormalized fields of [conversationId] after its
  /// messages changed: the latest message (highest [ChatMessage.seq]) and the
  /// unread count. [activity]: a message was added, so the conversation's
  /// last activity moves to now. Records a change only if something changed.
  Future<void> _touch(ChatWriter w, String conversationId,
      {bool activity = false}) async {
    final t = w.t;
    final before = await t.query('conversations',
        columns: ['last_message_id', 'unread_count'],
        where: 'id = ?',
        whereArgs: [conversationId]);
    if (before.isEmpty) return;
    final last = await t.rawQuery(
        'SELECT id FROM messages WHERE conversation_id = ? AND $_shown '
        'ORDER BY seq DESC LIMIT 1',
        [conversationId]);
    final lastId = last.isEmpty ? null : last.first['id'] as String;
    final unread = (await t.rawQuery(
            'SELECT COUNT(*) AS n FROM messages WHERE conversation_id = ? '
            'AND $_unreadWhere',
            [conversationId]))
        .first['n'] as int;
    if (!activity &&
        before.first['last_message_id'] == lastId &&
        before.first['unread_count'] == unread) {
      return;
    }
    await t.update(
        'conversations',
        {
          'last_message_id': lastId,
          'unread_count': unread,
          if (activity) 'last_activity': _now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: [conversationId]);
    w.changes.conversation(conversationId);
  }

  // ------------------------------------------------------------- messages

  /// Messages the history shows: not the placeholders of kept envelopes.
  static const _shown = "status != 'deferred'";

  /// History of a conversation, newest first, in pages: the [limit] messages
  /// before [beforeSeq] (exclusive), or the newest ones without it.
  Future<List<ChatMessage>> messages(String conversationId,
      {int? beforeSeq, int limit = 50}) async {
    final rows = await db.query('messages',
        where: beforeSeq == null
            ? 'conversation_id = ? AND $_shown'
            : 'conversation_id = ? AND $_shown AND seq < ?',
        whereArgs: [conversationId, ?beforeSeq],
        orderBy: 'seq DESC',
        limit: limit);
    return _hydrateMessages(rows);
  }

  Future<ChatMessage?> message(String id) async {
    final r = await db.query('messages', where: 'id = ?', whereArgs: [id]);
    if (r.isEmpty) return null;
    final att = await attachment(id);
    return ChatMessage.fromRow(r.first, attachment: att);
  }

  /// The messages of [conversationId] among [ids] (unordered).
  Future<List<ChatMessage>> messagesByIds(
      String conversationId, Iterable<String> ids) async {
    final list = ids.toList();
    final rows = <Map<String, Object?>>[];
    for (var i = 0; i < list.length; i += _sqlChunk) {
      final chunk = list.sublist(i, (i + _sqlChunk).clamp(0, list.length));
      final marks = List.filled(chunk.length, '?').join(',');
      rows.addAll(await db.query('messages',
          where: 'conversation_id = ? AND $_shown AND id IN ($marks)',
          whereArgs: [conversationId, ...chunk]));
    }
    return _hydrateMessages(rows);
  }

  Future<List<ChatMessage>> _hydrateMessages(
      List<Map<String, Object?>> rows) async {
    if (rows.isEmpty) return const [];
    final atts = await attachmentsByMessageIds(
        [for (final r in rows) r['id'] as String]);
    return [
      for (final r in rows)
        ChatMessage.fromRow(r, attachment: atts[r['id'] as String]),
    ];
  }

  Future<List<ChatMessage>> blocked(String conversationId) =>
      withStatus(conversationId, MessageStatus.blocked);

  /// Outgoing statuses of a message that was not encrypted and waits to be
  /// queued again.
  static const heldStatuses = {
    MessageStatus.blocked,
    MessageStatus.unreachable,
    MessageStatus.noPqKeys,
  };

  /// Outgoing messages of [conversationId] that wait to be queued again
  /// ([heldStatuses]), oldest first.
  Future<List<ChatMessage>> held(String conversationId) async {
    final rows = await db.query('messages',
        where: 'conversation_id = ? AND outgoing = 1 '
            'AND status IN (${List.filled(heldStatuses.length, '?').join(',')})',
        whereArgs: [conversationId, for (final s in heldStatuses) s.name],
        orderBy: 'seq');
    return _hydrateMessages(rows);
  }

  /// Outgoing messages of [conversationId] stored as [MessageStatus.pending]
  /// or [MessageStatus.uploading] that have not been encrypted into `outbox`
  /// yet (waiting for an attachment upload, key claim, or sender-key
  /// distribution while offline), oldest first.
  Future<List<ChatMessage>> unencryptedPending(String conversationId) async {
    final rows = await db.rawQuery(
      'SELECT m.* FROM messages m '
      'WHERE m.conversation_id = ? AND m.outgoing = 1 AND m.status IN (?, ?) '
      'AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.message_id = m.id) '
      'ORDER BY m.seq',
      [
        conversationId,
        MessageStatus.pending.name,
        MessageStatus.uploading.name,
      ],
    );
    return _hydrateMessages(rows);
  }

  /// Outgoing messages of [conversationId] that are not in `outbox` yet:
  /// [heldStatuses] and unencrypted [MessageStatus.pending] /
  /// [MessageStatus.uploading] messages, in strict local `seq` order.
  Future<List<ChatMessage>> unqueued(String conversationId) async {
    final rows = await db.rawQuery(
      'SELECT m.* FROM messages m '
      'WHERE m.conversation_id = ? AND m.outgoing = 1 '
      'AND (m.status IN (${List.filled(heldStatuses.length, '?').join(',')}) '
      '  OR (m.status IN (?, ?) AND NOT EXISTS '
      '      (SELECT 1 FROM outbox o WHERE o.message_id = m.id))) '
      'ORDER BY m.seq',
      [
        conversationId,
        for (final s in heldStatuses) s.name,
        MessageStatus.pending.name,
        MessageStatus.uploading.name,
      ],
    );
    return _hydrateMessages(rows);
  }

  /// Whether [messageId] already has an encrypted row in `outbox`.
  Future<bool> isInOutbox(String messageId) async {
    final rows = await db.query(
      'outbox',
      columns: ['1'],
      where: 'message_id = ?',
      whereArgs: [messageId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Direct contacts with outgoing [MessageStatus.pending] or
  /// [MessageStatus.uploading] messages not yet encrypted into `outbox`.
  Future<List<String>> peersWithUnencryptedPending() async => [
        for (final r in await db.rawQuery(
            'SELECT DISTINCT c.peer_user_id AS peer FROM messages m '
            'JOIN conversations c ON c.id = m.conversation_id '
            "WHERE c.kind = 'direct' AND m.outgoing = 1 AND m.status IN (?, ?) "
            'AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.message_id = m.id)',
            [MessageStatus.pending.name, MessageStatus.uploading.name]))
          r['peer'] as String,
      ];

  /// Groups with outgoing [MessageStatus.pending] or [MessageStatus.uploading]
  /// messages not yet encrypted into `outbox`.
  Future<List<String>> groupsWithUnencryptedPending() async => [
        for (final r in await db.rawQuery(
            'SELECT DISTINCT c.group_id AS gid FROM messages m '
            'JOIN conversations c ON c.id = m.conversation_id '
            "WHERE c.kind = 'group' AND m.outgoing = 1 AND m.status IN (?, ?) "
            'AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.message_id = m.id)',
            [MessageStatus.pending.name, MessageStatus.uploading.name]))
          r['gid'] as String,
      ];

  /// Contacts with outgoing messages held as [MessageStatus.unreachable]
  /// (retried automatically after the contact is re-read).
  Future<List<String>> peersWithUnreachable() async => [
        for (final r in await db.rawQuery(
            'SELECT DISTINCT c.peer_user_id AS peer FROM messages m '
            'JOIN conversations c ON c.id = m.conversation_id '
            "WHERE c.kind = 'direct' AND m.outgoing = 1 AND m.status = ?",
            [MessageStatus.unreachable.name]))
          r['peer'] as String,
      ];

  /// Messages of [conversationId] in status [s], oldest first.
  Future<List<ChatMessage>> withStatus(
          String conversationId, MessageStatus s) async =>
      [
        for (final r in await db.query('messages',
            where: 'conversation_id = ? AND status = ?',
            whereArgs: [conversationId, s.name],
            orderBy: 'seq'))
          ChatMessage.fromRow(r),
      ];

  /// Unread incoming messages: texts, and also ones that could not be opened
  /// or shown (undecryptable, unsupported), so they are not missed.
  static const _unreadWhere =
      'outgoing = 0 AND read_at IS NULL AND status IN ${AppDb.unreadStatuses}';

  /// IDs of incoming messages of [conversationId] not yet marked read
  /// locally, oldest first. [receiptable]: only those a read receipt can name
  /// (not undecryptable ones: their id is the envelope's, unknown to the
  /// sender).
  Future<List<String>> unreadIncomingIds(String conversationId,
          {bool receiptable = false}) async =>
      [
        for (final r in await db.query('messages',
            columns: ['id'],
            where: 'conversation_id = ? AND $_unreadWhere'
                '${receiptable ? " AND status != 'undecryptable'" : ''}',
            whereArgs: [conversationId],
            orderBy: 'seq'))
          r['id'] as String,
      ];

  /// Stores a new incoming message; one with an id already stored is ignored
  /// (a redelivered envelope). Returns whether it was stored.
  Future<bool> insertIncoming(ChatWriter w, ChatMessage m) async {
    final seq = w.reuseSeq;
    w.reuseSeq = null;
    final rowId = await w.t.insert(
        'messages', {...m.toRow(), 'seq': ?seq},
        conflictAlgorithm: ConflictAlgorithm.ignore);
    if (rowId == 0) return false;
    w.changes.message(m.conversationId, m.id);
    await _touch(w, m.conversationId, activity: true);
    return true;
  }

  /// Stores an outgoing message, or updates the status of one already stored
  /// (a held message sent again). An update keeps its place ([ChatMessage.seq]).
  Future<void> saveOutgoing(ChatWriter w, ChatMessage m) async {
    final updated = await w.t.update('messages', {'status': m.status.name},
        where: 'id = ?', whereArgs: [m.id]);
    if (updated == 0) await w.t.insert('messages', m.toRow());
    w.changes.message(m.conversationId, m.id);
    await _touch(w, m.conversationId, activity: updated == 0);
    // The chat list shows the latest message with its status.
    if (updated > 0) await _lastChanged(w, m.conversationId, [m.id]);
  }

  /// [saveOutgoing] in its own transaction.
  Future<void> storeOutgoing(ChatMessage m) => write((w) => saveOutgoing(w, m));

  static const _sqlChunk = 200;

  /// Marks incoming messages of [conversationId] as read locally.
  Future<void> markIncomingRead(
      String conversationId, List<String> ids, DateTime at) async {
    if (ids.isEmpty) return;
    await write((w) => markIncomingReadIn(w, conversationId, ids, at));
  }

  /// [markIncomingRead] inside an existing transaction.
  Future<void> markIncomingReadIn(ChatWriter w, String conversationId,
      List<String> ids, DateTime at) async {
    final ts = at.millisecondsSinceEpoch;
    var n = 0;
    for (var i = 0; i < ids.length; i += _sqlChunk) {
      final chunk = ids.sublist(i, (i + _sqlChunk).clamp(0, ids.length));
      final marks = List.filled(chunk.length, '?').join(',');
      final changed = await w.t.rawUpdate(
        'UPDATE messages SET read_at = ? '
        'WHERE conversation_id = ? AND outgoing = 0 AND read_at IS NULL '
        'AND id IN ($marks)',
        [ts, conversationId, ...chunk],
      );
      // Ids of the chunk, not only the changed rows: finding those would
      // cost a query, and re-reading a few unchanged messages is cheap.
      if (changed > 0) {
        for (final id in chunk) {
          w.changes.message(conversationId, id);
        }
      }
      n += changed;
    }
    if (n > 0) await _touch(w, conversationId);
  }

  /// Applies a read receipt: outgoing messages of [conversationId] among
  /// [ids] become [MessageStatus.read]. Ids of other conversations are
  /// ignored. Returns how many messages changed.
  Future<int> markOutgoingRead(ChatWriter w, String conversationId,
      List<String> ids, DateTime at) async {
    if (ids.isEmpty) return 0;
    final ts = at.millisecondsSinceEpoch;
    var total = 0;
    for (var i = 0; i < ids.length; i += _sqlChunk) {
      final chunk = ids.sublist(i, (i + _sqlChunk).clamp(0, ids.length));
      final marks = List.filled(chunk.length, '?').join(',');
      final n = await w.t.rawUpdate(
        'UPDATE messages SET status = ?, read_at = ? '
        'WHERE conversation_id = ? AND outgoing = 1 AND status IN (?, ?) '
        'AND id IN ($marks)',
        [
          MessageStatus.read.name,
          ts,
          conversationId,
          MessageStatus.pending.name,
          MessageStatus.sent.name,
          ...chunk,
        ],
      );
      if (n > 0) {
        for (final id in chunk) {
          w.changes.message(conversationId, id);
        }
        await _lastChanged(w, conversationId, chunk);
      }
      total += n;
    }
    return total;
  }

  /// The chat list shows the latest message ([ChatSummary.last]): when one of
  /// [ids] is it, its conversation changed too.
  Future<void> _lastChanged(
      ChatWriter w, String conversationId, Iterable<String> ids) async {
    final r = await w.t.query('conversations',
        columns: ['last_message_id'],
        where: 'id = ?',
        whereArgs: [conversationId]);
    if (r.isNotEmpty && ids.contains(r.first['last_message_id'])) {
      w.changes.conversation(conversationId);
    }
  }

  // ------------------------------------------------------------- inbox

  Future<bool> seen(String envelopeId) async => (await db.query(
          'seen_envelopes',
          where: 'envelope_id = ?',
          whereArgs: [envelopeId]))
      .isNotEmpty;

  /// Records an envelope as processed (dedup when an ACK was lost).
  Future<void> markSeen(Transaction t, String envelopeId) => t.insert(
      'seen_envelopes', {'envelope_id': envelopeId},
      conflictAlgorithm: ConflictAlgorithm.ignore);

  /// Parks an envelope the client cannot process now (group traffic, a
  /// hidden payload, a decrypt fault of this device) so it can be ACKed on
  /// the server and processed later.
  Future<void> parkEnvelope(DatabaseExecutor e, String envelopeId, String kind,
          String rawJson) =>
      e.insert(
        'pending_envelopes',
        {
          'envelope_id': envelopeId,
          'kind': kind,
          'raw_json': rawJson,
          'received_at': _now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );

  // ------------------------------------------------------------- attachments

  Future<AttachmentRecord?> attachment(String messageId) async {
    final rows = await db.query('attachments',
        where: 'message_id = ?', whereArgs: [messageId]);
    return rows.isEmpty ? null : AttachmentRecord.fromRow(rows.first);
  }

  Future<Map<String, AttachmentRecord>> attachmentsByMessageIds(
      Iterable<String> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return const {};
    final out = <String, AttachmentRecord>{};
    for (var i = 0; i < list.length; i += _sqlChunk) {
      final chunk = list.sublist(i, (i + _sqlChunk).clamp(0, list.length));
      final marks = List.filled(chunk.length, '?').join(',');
      for (final r in await db.query('attachments',
          where: 'message_id IN ($marks)', whereArgs: chunk)) {
        final att = AttachmentRecord.fromRow(r);
        out[att.messageId] = att;
      }
    }
    return out;
  }

  Future<void> saveAttachment(ChatWriter w, AttachmentRecord a) async {
    await w.t.insert('attachments', a.toRow(),
        conflictAlgorithm: ConflictAlgorithm.replace);
    w.changes.message(a.conversationId, a.messageId);
    await _lastChanged(w, a.conversationId, [a.messageId]);
  }

  Future<void> updateAttachment(
    String messageId,
    Map<String, Object?> fields, {
    String? conversationId,
  }) =>
      write((w) async {
        final updated = await w.t.update('attachments', fields,
            where: 'message_id = ?', whereArgs: [messageId]);
        if (updated == 0) return;
        var convId = conversationId;
        if (convId == null) {
          final r = await w.t.query('attachments',
              columns: ['conversation_id'],
              where: 'message_id = ?',
              whereArgs: [messageId]);
          if (r.isNotEmpty) convId = r.first['conversation_id'] as String;
        }
        if (convId != null) {
          w.changes.message(convId, messageId);
          await _lastChanged(w, convId, [messageId]);
        }
      });

  /// Atomically updates an outgoing attachment message's status unless the
  /// attachment was concurrently cancelled, already queued in `outbox`, or
  /// already sent/read. When [onlyFrom] is provided, updates only if the
  /// current status is in [onlyFrom].
  Future<bool> updateAttachmentMessageStatusIfNotCancelled(
    String messageId,
    MessageStatus status, {
    Set<MessageStatus>? onlyFrom,
  }) async {
    var updated = 0;
    await write((w) async {
      final rows = await w.t.query(
        'messages',
        columns: ['conversation_id'],
        where: 'id = ?',
        whereArgs: [messageId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final convId = rows.first['conversation_id'] as String;
      final fromClause = onlyFrom == null
          ? 'AND status NOT IN (?, ?)'
          : 'AND status IN (${List.filled(onlyFrom.length, '?').join(',')})';
      final args = <Object?>[
        status.name,
        messageId,
        if (onlyFrom == null) ...[
          MessageStatus.sent.name,
          MessageStatus.read.name,
        ] else
          for (final s in onlyFrom) s.name,
        AttachmentTransferState.cancelled.name,
      ];
      updated = await w.t.rawUpdate(
        'UPDATE messages SET status = ? '
        'WHERE id = ? '
        '$fromClause '
        'AND NOT EXISTS (SELECT 1 FROM attachments a '
        '  WHERE a.message_id = messages.id AND a.transfer_state = ?) '
        'AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.message_id = messages.id)',
        args,
      );
      if (updated > 0) {
        w.changes.message(convId, messageId);
        await _lastChanged(w, convId, [messageId]);
      }
    });
    return updated > 0;
  }

  Future<List<AttachmentRecord>> pendingUploadAttachments() async {
    final rows = await db.rawQuery(
      'SELECT a.* FROM attachments a '
      'JOIN messages m ON m.id = a.message_id '
      'WHERE a.outgoing = 1 '
      'AND a.transfer_state IN (?, ?, ?) '
      'AND m.status NOT IN (?, ?, ?) '
      'AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.message_id = a.message_id) '
      'ORDER BY m.seq',
      [
        AttachmentTransferState.uploading.name,
        AttachmentTransferState.uploaded.name,
        AttachmentTransferState.committed.name,
        MessageStatus.sent.name,
        MessageStatus.read.name,
        MessageStatus.failed.name,
      ],
    );
    return [for (final r in rows) AttachmentRecord.fromRow(r)];
  }

  Future<List<AttachmentRecord>> pendingDownloadAttachments() async {
    final rows = await db.query(
      'attachments',
      where: 'outgoing = 0 AND transfer_state = ?',
      whereArgs: [AttachmentTransferState.downloading.name],
      orderBy: 'created_at',
    );
    return [for (final r in rows) AttachmentRecord.fromRow(r)];
  }

  Future<Set<String>> allLocalAttachmentPaths() async {
    final rows = await db.query(
      'attachments',
      columns: ['local_path'],
      where: 'local_path IS NOT NULL',
    );
    return {
      for (final r in rows)
        if (r['local_path'] is String && (r['local_path'] as String).isNotEmpty)
          r['local_path'] as String,
    };
  }

  /// Deletes a single message, its outbox row (if any), and its attachment row
  /// in one transaction. Returns the attachment's `local_path` (if any) so the
  /// caller can remove the encrypted file from disk.
  Future<String?> deleteMessage(String messageId) => write((w) async {
        final msgRows = await w.t.query('messages',
            columns: ['conversation_id'],
            where: 'id = ?',
            whereArgs: [messageId]);
        final attRows = await w.t.query('attachments',
            columns: ['local_path'],
            where: 'message_id = ?',
            whereArgs: [messageId]);
        final localPath = attRows.isEmpty
            ? null
            : attRows.first['local_path'] as String?;
        await w.t.delete('outbox',
            where: 'message_id = ?', whereArgs: [messageId]);
        await w.t.delete('attachments',
            where: 'message_id = ?', whereArgs: [messageId]);
        await w.t.delete('messages',
            where: 'id = ?', whereArgs: [messageId]);
        if (msgRows.isNotEmpty) {
          final convId = msgRows.first['conversation_id'] as String;
          w.changes.message(convId, messageId);
          await _touch(w, convId);
        }
        return localPath;
      });

  /// Deletes all messages and attachments of [conversationId] in one
  /// transaction. Returns all local ciphertext file paths to unlink from disk.
  Future<List<String>> deleteConversationMessages(String conversationId) =>
      write((w) async {
        final attRows = await w.t.query('attachments',
            columns: ['local_path'],
            where: 'conversation_id = ? AND local_path IS NOT NULL',
            whereArgs: [conversationId]);
        final paths = [
          for (final r in attRows)
            if (r['local_path'] is String &&
                (r['local_path'] as String).isNotEmpty)
              r['local_path'] as String,
        ];
        await w.t.rawDelete(
            'DELETE FROM outbox WHERE message_id IN '
            '(SELECT id FROM messages WHERE conversation_id = ?)',
            [conversationId]);
        await w.t.delete('attachments',
            where: 'conversation_id = ?', whereArgs: [conversationId]);
        await w.t.delete('messages',
            where: 'conversation_id = ?', whereArgs: [conversationId]);
        await _touch(w, conversationId);
        w.changes.conversation(conversationId);
        return paths;
      });

  // ------------------------------------------------------------- outbox

  Future<List<OutboxEntry>> outbox() async => [
        for (final r in await db.query('outbox', orderBy: 'created_at, rowid'))
          OutboxEntry(
            r['client_message_id'] as String,
            r['message_id'] as String,
            r['peer'] as String?,
            r['device_id'] as String?,
            r['ciphertext'] as Uint8List,
            silent: (r['silent'] as int? ?? 0) != 0,
            groupId: r['group_id'] as String?,
            groupVersion: r['group_version'] as int?,
            skdmGroupId: r['skdm_group_id'] as String?,
            skdmDistributionId: r['skdm_distribution_id'] as String?,
            attachmentIds: _decodeAttachmentIds(r['attachment_ids']),
          ),
      ];

  static List<String> _decodeAttachmentIds(Object? raw) {
    if (raw is! String || raw.isEmpty) return const [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    return decoded.whereType<String>().toList();
  }

  /// Queues prepared ciphertext. A retry must resend exactly these bytes
  /// with the same client_message_id (server-side dedup).
  Future<void> enqueue(ChatWriter w, OutboxEntry e) => w.t.insert('outbox', {
        'client_message_id': e.clientMessageId,
        'message_id': e.messageId,
        'peer': e.peer,
        'device_id': e.deviceId,
        'group_id': e.groupId,
        'group_version': e.groupVersion,
        'skdm_group_id': e.skdmGroupId,
        'skdm_distribution_id': e.skdmDistributionId,
        'attachment_ids':
            e.attachmentIds.isEmpty ? null : jsonEncode(e.attachmentIds),
        'ciphertext': e.ciphertext,
        'created_at': _now().millisecondsSinceEpoch,
        'silent': e.silent ? 1 : 0,
      });

  Future<void> removeOutbox(String clientMessageId) => db.delete('outbox',
      where: 'client_message_id = ?', whereArgs: [clientMessageId]);

  /// Removes [e] from the outbox and, if it carried an SKDM, clears its
  /// `group_skdm_sent` rows so the SKDM will be re-sent on the next attempt.
  Future<void> dropOutboxEntry(OutboxEntry e) => db.transaction((t) async {
        await t.delete('outbox',
            where: 'client_message_id = ?', whereArgs: [e.clientMessageId]);
        if (e.skdmGroupId != null &&
            e.skdmDistributionId != null &&
            e.peer != null) {
          await clearSkdmSentForUser(
              t, e.skdmGroupId!, e.skdmDistributionId!, e.peer!);
        }
      });

  /// Removes the outbox entry and sets the message status in one transaction.
  /// Never downgrades a message that has already been marked [MessageStatus.read]
  /// or a local [MessageStatus.system] notice. When a failed entry carried an
  /// SKDM, clears its `group_skdm_sent` rows so it will be retried later.
  Future<void> finishOutbox(OutboxEntry e, MessageStatus s,
          {int? undeliveredCount}) =>
      write((w) async {
        await w.t.delete('outbox',
            where: 'client_message_id = ?', whereArgs: [e.clientMessageId]);
        if (s == MessageStatus.failed &&
            e.skdmGroupId != null &&
            e.skdmDistributionId != null &&
            e.peer != null) {
          await clearSkdmSentForUser(
              w.t, e.skdmGroupId!, e.skdmDistributionId!, e.peer!);
        }
        if (e.messageId.isEmpty) return;
        final rows = await w.t.query('messages',
            columns: ['conversation_id'],
            where: 'id = ?',
            whereArgs: [e.messageId]);
        if (rows.isEmpty) return;
        final n = await w.t.update(
            'messages',
            {
              'status': s.name,
              'undelivered_count': ?undeliveredCount,
            },
            where: 'id = ? AND status NOT IN (?, ?)',
            whereArgs: [
              e.messageId,
              MessageStatus.read.name,
              MessageStatus.system.name,
            ]);
        if (n > 0) {
          final conversationId = rows.first['conversation_id'] as String;
          w.changes.message(conversationId, e.messageId);
          await _lastChanged(w, conversationId, [e.messageId]);
        }
      });

  /// The server refused the device set of a direct envelope to [peer]: every
  /// queued direct envelope to [peer] was encrypted for that set, so all of
  /// them leave the outbox in one transaction, in order. Their messages get
  /// [status] (never downgrading read or system ones); service envelopes
  /// (receipts) are dropped, and an SKDM's `group_skdm_sent` rows are cleared
  /// so it is sent again.
  Future<void> holdPeerOutbox(String peer, MessageStatus status) =>
      write((w) async {
        final t = w.t;
        final rows = await t.query('outbox',
            where: 'peer = ? AND group_id IS NULL',
            whereArgs: [peer],
            orderBy: 'created_at, rowid');
        for (final r in rows) {
          await t.delete('outbox',
              where: 'client_message_id = ?',
              whereArgs: [r['client_message_id']]);
          final gid = r['skdm_group_id'] as String?;
          final dist = r['skdm_distribution_id'] as String?;
          if (gid != null && dist != null) {
            await clearSkdmSentForUser(t, gid, dist, peer);
          }
          final messageId = r['message_id'] as String;
          if (messageId.isEmpty) continue;
          final m = await t.query('messages',
              columns: ['conversation_id'],
              where: 'id = ?',
              whereArgs: [messageId]);
          if (m.isEmpty) continue;
          final n = await t.update('messages', {'status': status.name},
              where: 'id = ? AND status NOT IN (?, ?)',
              whereArgs: [
                messageId,
                MessageStatus.read.name,
                MessageStatus.system.name,
              ]);
          if (n > 0) {
            final conversationId = m.first['conversation_id'] as String;
            w.changes.message(conversationId, messageId);
            await _lastChanged(w, conversationId, [messageId]);
          }
        }
      });

  // ------------------------------------------------------------- groups

  /// Creates the group conversation for [groupId] unless it exists.
  Future<String> ensureGroupConversation(ChatWriter w, String groupId) async {
    final id = Conversation.groupConversationId(groupId);
    final n = await w.t.rawInsert(
        'INSERT OR IGNORE INTO conversations '
        '(id, kind, group_id, unread_count, created_at) VALUES (?, ?, ?, 0, ?)',
        [
          id,
          ConversationKind.group.name,
          groupId,
          _now().millisecondsSinceEpoch,
        ]);
    if (n > 0) {
      w.changes.list = true;
      w.changes.conversation(id);
    }
    return id;
  }

  Future<GroupInfo?> group(String groupId) async {
    final r = await db.query('groups',
        where: 'group_id = ?', whereArgs: [groupId]);
    return r.isEmpty ? null : GroupInfo.fromRow(r.first);
  }

  Future<List<GroupInfo>> groups() async => [
        for (final r in await db.query('groups')) GroupInfo.fromRow(r),
      ];

  Future<List<GroupMember>> groupMembers(String groupId) async => [
        for (final r in await db.query('group_members',
            where: 'group_id = ?',
            whereArgs: [groupId],
            orderBy: "CASE role WHEN 'owner' THEN 0 ELSE 1 END, display_name"))
          GroupMember.fromRow(r),
      ];

  Future<List<GroupMemberDevice>> groupMemberDevices(String groupId) async => [
        for (final r in await db.query('group_member_devices',
            where: 'group_id = ?', whereArgs: [groupId]))
          GroupMemberDevice.fromRow(r),
      ];

  Future<bool> isGroupMember(String userId) async {
    final rows = await db.rawQuery(
        'SELECT 1 FROM group_members m '
        'JOIN groups g ON g.group_id = m.group_id '
        'WHERE m.user_id = ? AND g.closed = 0 AND g.my_role IS NOT NULL '
        'LIMIT 1',
        [userId]);
    return rows.isNotEmpty;
  }

  Future<bool> hasMemberDeviceForUser(String userId, String deviceId) async {
    final rows = await db.query('group_member_devices',
        columns: ['device_id'],
        where: 'user_id = ? AND device_id = ?',
        whereArgs: [userId, deviceId],
        limit: 1);
    return rows.isNotEmpty;
  }

  /// Whether [deviceId] is already associated with a user other than [userId]
  /// in `device_owners`, `contacts`, `contact_devices`, or `group_member_devices`.
  Future<bool> deviceBelongsToOtherUser(
      DatabaseExecutor ex, String userId, String deviceId) async {
    final owner = await ex.query('device_owners',
        columns: ['user_id'],
        where: 'device_id = ? AND user_id != ?',
        whereArgs: [deviceId, userId],
        limit: 1);
    if (owner.isNotEmpty) return true;
    final c = await ex.query('contacts',
        columns: ['user_id'],
        where: 'device_id = ? AND user_id != ?',
        whereArgs: [deviceId, userId],
        limit: 1);
    if (c.isNotEmpty) return true;
    final cd = await ex.query('contact_devices',
        columns: ['user_id'],
        where: 'device_id = ? AND user_id != ?',
        whereArgs: [deviceId, userId],
        limit: 1);
    if (cd.isNotEmpty) return true;
    final gm = await ex.query('group_member_devices',
        columns: ['user_id'],
        where: 'device_id = ? AND user_id != ?',
        whereArgs: [deviceId, userId],
        limit: 1);
    return gm.isNotEmpty;
  }

  /// Durably records the first observed owner of [deviceId] (never deleted
  /// on group leave/remove).
  Future<void> recordDeviceOwner(
          DatabaseExecutor ex, String deviceId, String userId) =>
      ex.insert(
        'device_owners',
        {'device_id': deviceId, 'user_id': userId},
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );

  /// Whether the protocol store holds a key for [c]'s device other than the
  /// one the user trusts (a session may run on it). If so it becomes the
  /// contact's current key, so the chat shows "key changed" and sending waits
  /// for the user; an existing session is used only when this is false.
  Future<bool> markUntrustedStoredKey(Contact c) async {
    final d = c.deviceId;
    if (d == null) return false;
    final stored = await storedIdentityKey(db, d);
    if (stored == null) return false;
    final v = c.verifiedKey;
    // No trusted key: nothing the user could confirm (does not happen for a
    // contact with a device).
    if (v == null || bytesEqual(stored, v)) return false;
    await write((w) => markKeyMismatch(w, c.userId, d, stored));
    return true;
  }

  /// The stored identity key in `identities` for `$deviceId.1`, or null.
  Future<Uint8List?> storedIdentityKey(
      DatabaseExecutor ex, String deviceId) async {
    final rows = await ex.query('identities',
        columns: ['key'],
        where: 'address = ?',
        whereArgs: ['$deviceId.1'],
        limit: 1);
    return rows.isEmpty ? null : rows.first['key'] as Uint8List?;
  }

  /// The recorded identity key for `(userId, deviceId)` in `contact_devices`,
  /// or null if absent.
  Future<Uint8List?> contactDeviceHistoryKey(
      DatabaseExecutor ex, String userId, String deviceId) async {
    final rows = await ex.query('contact_devices',
        columns: ['identity_key'],
        where: 'user_id = ? AND device_id = ?',
        whereArgs: [userId, deviceId],
        limit: 1);
    return rows.isEmpty ? null : rows.first['identity_key'] as Uint8List?;
  }

  /// The recorded identity key for `(groupId, userId, deviceId)` in
  /// `group_member_devices`, or null if absent.
  Future<Uint8List?> memberDeviceKey(DatabaseExecutor ex, String groupId,
      String userId, String deviceId) async {
    final rows = await ex.query('group_member_devices',
        columns: ['identity_key'],
        where: 'group_id = ? AND user_id = ? AND device_id = ?',
        whereArgs: [groupId, userId, deviceId],
        limit: 1);
    return rows.isEmpty ? null : rows.first['identity_key'] as Uint8List?;
  }

  /// Positive ownership check for a contact's previous device: returns true
  /// only if BOTH:
  /// 1. `(userId, deviceId)` is recorded in `contact_devices`; AND
  /// 2. the stored `identities` key for `$deviceId.1` matches the key recorded
  ///    in `contact_devices`.
  ///
  /// Devices known only from `group_member_devices` or belonging to another
  /// user's history never satisfy this check.
  Future<bool> isKnownDeviceForContact(String userId, String deviceId) async {
    final histKey = await contactDeviceHistoryKey(db, userId, deviceId);
    if (histKey == null) return false;
    final storedKey = await storedIdentityKey(db, deviceId);
    if (storedKey == null) return false;
    return bytesEqual(storedKey, histKey);
  }

  /// Whether [userId] is a current member of active [groupId] and [deviceId]
  /// is registered under [userId] in `group_member_devices` for [groupId].
  Future<bool> isMemberDevice(DatabaseExecutor ex, String groupId,
      String userId, String deviceId) async {
    final rows = await ex.rawQuery(
        'SELECT 1 FROM groups g '
        'JOIN group_members m ON m.group_id = g.group_id AND m.user_id = ? '
        'JOIN group_member_devices d ON d.group_id = g.group_id '
        '  AND d.user_id = m.user_id AND d.device_id = ? '
        'WHERE g.group_id = ? AND g.closed = 0 AND g.my_role IS NOT NULL '
        'LIMIT 1',
        [userId, deviceId, groupId]);
    return rows.isNotEmpty;
  }

  /// Stores or updates a group snapshot from the server (`POST /v1/groups`,
  /// `GET /v1/groups`, `GET /v1/groups/{id}/state`, `respond`). Preserves
  /// local `name`, `name_version`, `state_cursor` and `my_distribution_id`
  /// unless explicitly passed.
  Future<void> upsertGroupSnapshot(
    ChatWriter w,
    Map<String, dynamic> j, {
    String? name,
    String? stateCursor,
    bool rotateSenderKey = false,
    bool recordJoinedNotice = false,
    bool recordOwnerAtSnapshotVersion = true,
  }) async {
    final t = w.t;
    final groupId = j['group_id'] as String;
    final version = j['version'] as int;
    final ownerId = j['owner_id'] as String;
    final closed = j['closed'] == true;
    final myRole = j['my_role'] as String?;
    final myJoinedVersion = j['my_joined_version'] as int?;

    final existing = await t.query('groups',
        where: 'group_id = ?', whereArgs: [groupId]);
    final prev = existing.isEmpty ? null : GroupInfo.fromRow(existing.first);

    // Rotate own sender key if requested, if we are no longer an active member,
    // or if we just re-joined the group (previous period's key cannot be trusted).
    final activeNow = !closed && myRole != null;
    final rejoined = prev != null &&
        activeNow &&
        (!prev.isActiveMember ||
            (myJoinedVersion != null &&
                prev.myJoinedVersion != null &&
                myJoinedVersion != prev.myJoinedVersion));
    final shouldClearKey = rotateSenderKey || !activeNow || rejoined;

    final effectiveName =
        name ?? (prev != null && prev.name.isNotEmpty ? prev.name : '');
    final effectiveCursor = stateCursor ?? prev?.stateCursor;
    final effectiveDistId = shouldClearKey ? null : prev?.myDistributionId;

    await t.insert(
      'groups',
      {
        'group_id': groupId,
        'name': effectiveName,
        'name_version': prev?.nameVersion ?? 0,
        'version': version,
        'owner_id': ownerId,
        'closed': closed ? 1 : 0,
        'my_role': myRole,
        'my_joined_version': myJoinedVersion ?? prev?.myJoinedVersion,
        'state_cursor': effectiveCursor,
        'my_distribution_id': effectiveDistId,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    if (shouldClearKey) {
      await t.delete('group_skdm_sent',
          where: 'group_id = ?', whereArgs: [groupId]);
    }

    // Record owner history when first seeing the group or when ownership changed,
    // unless the caller supplies exact event versions from /state.
    if (recordOwnerAtSnapshotVersion && (prev == null || prev.ownerId != ownerId)) {
      await t.insert(
        'group_owner_history',
        {
          'group_id': groupId,
          'from_version': version,
          'owner_id': ownerId,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }

    final members = j['members'] as List?;
    if (members != null) {
      final memberList = members.cast<Map<String, dynamic>>();
      // Reject any device_id claimed for two different users in this snapshot.
      final deviceOwners = <String, Set<String>>{};
      for (final raw in memberList) {
        final uid = raw['user_id'] as String;
        for (final d in (raw['devices'] as List? ?? const [])
            .cast<Map<String, dynamic>>()) {
          deviceOwners.putIfAbsent(d['device_id'] as String, () => {}).add(uid);
        }
      }
      await t.delete('group_members',
          where: 'group_id = ?', whereArgs: [groupId]);
      await t.delete('group_member_devices',
          where: 'group_id = ?', whereArgs: [groupId]);
      for (final raw in memberList) {
        final uid = raw['user_id'] as String;
        // Devices refused below (listed for two people, recorded for
        // someone else, or a key other than the stored one) are counted, so
        // the group screen shows the member as unreachable and sending does
        // not re-read the state for them every time.
        var rejected = 0;
        final accepted = <Map<String, dynamic>>[];
        for (final d in (raw['devices'] as List? ?? const [])
            .cast<Map<String, dynamic>>()) {
          final devId = d['device_id'] as String;
          final devKey = _b64OrNull(d['identity_key']);
          final storedKey = await storedIdentityKey(t, devId);
          if ((deviceOwners[devId]?.length ?? 0) > 1 ||
              await deviceBelongsToOtherUser(t, uid, devId) ||
              (storedKey != null &&
                  (devKey == null || !bytesEqual(storedKey, devKey)))) {
            rejected++;
            continue;
          }
          accepted.add(d);
        }
        await t.insert('group_members', {
          'group_id': groupId,
          'user_id': uid,
          'display_name': raw['display_name'] as String? ?? '',
          'role': raw['role'] as String? ?? 'member',
          'joined_version': raw['joined_version'] as int? ?? 0,
          'rejected_devices': rejected,
        });
        for (final d in accepted) {
          final devId = d['device_id'] as String;
          final devKey = _b64OrNull(d['identity_key']);
          await recordDeviceOwner(t, devId, uid);
          await t.insert(
            'group_member_devices',
            {
              'group_id': groupId,
              'user_id': uid,
              'device_id': devId,
              'identity_key': devKey,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
    }

    final convId = await ensureGroupConversation(w, groupId);
    if (recordJoinedNotice && myJoinedVersion != null) {
      await insertSystemMessage(
        w,
        id: 'sys:joined:$groupId:$myJoinedVersion',
        conversationId: convId,
        body: 'joined',
        sentAt: _now(),
      );
    }
    w.changes.list |= prev == null;
    w.changes.conversation(convId);
  }

  /// Body of the system notice in a direct chat: a message came from a
  /// device of the contact with a key other than the one recorded for it
  /// (shown as undecryptable).
  static const deviceKeyMismatchNotice = 'device_key_mismatch';

  /// Inserts a local system notice (idempotent by [id]).
  Future<bool> insertSystemMessage(
    ChatWriter w, {
    required String id,
    required String conversationId,
    required String body,
    required DateTime sentAt,
  }) async {
    final rowId = await w.t.insert(
      'messages',
      ChatMessage(
        id: id,
        conversationId: conversationId,
        outgoing: false,
        body: body,
        sentAt: sentAt,
        status: MessageStatus.system,
      ).toRow(),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    if (rowId == 0) return false;
    w.changes.message(conversationId, id);
    await _touch(w, conversationId, activity: true);
    return true;
  }

  /// Records a single owner change in `group_owner_history`.
  Future<void> recordOwnerHistory(
          Transaction t, String groupId, int fromVersion, String ownerId) =>
      t.insert(
        'group_owner_history',
        {
          'group_id': groupId,
          'from_version': fromVersion,
          'owner_id': ownerId,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

  /// The owner of [groupId] at [version], or the current `groups.owner_id` if
  /// no history entry precedes [version].
  Future<String?> ownerAtVersion(
      DatabaseExecutor ex, String groupId, int version) async {
    final rows = await ex.query(
      'group_owner_history',
      columns: ['owner_id'],
      where: 'group_id = ? AND from_version <= ?',
      whereArgs: [groupId, version],
      orderBy: 'from_version DESC',
      limit: 1,
    );
    if (rows.isNotEmpty) return rows.first['owner_id'] as String;
    final g = await ex.query('groups',
        columns: ['owner_id'], where: 'group_id = ?', whereArgs: [groupId]);
    return g.isEmpty ? null : g.first['owner_id'] as String;
  }

  /// The version of the most recent recorded ownership change (or creation)
  /// for [groupId].
  Future<int> latestOwnerChangeVersion(
      DatabaseExecutor ex, String groupId) async {
    final rows = await ex.rawQuery(
      'SELECT MAX(from_version) AS v FROM group_owner_history WHERE group_id = ?',
      [groupId],
    );
    return (rows.first['v'] as int?) ?? 0;
  }

  /// Invalidates this device's sender key for [groupId] so a fresh
  /// distribution id is generated and distributed before the next send.
  Future<void> invalidateOwnSenderKey(Transaction t, String groupId) async {
    await t.update('groups', {'my_distribution_id': null},
        where: 'group_id = ?', whereArgs: [groupId]);
    await t.delete('group_skdm_sent',
        where: 'group_id = ?', whereArgs: [groupId]);
  }

  Future<void> clearSkdmSentForUser(DatabaseExecutor ex, String groupId,
          String distributionId, String userId) =>
      ex.delete(
        'group_skdm_sent',
        where: 'group_id = ? AND distribution_id = ? AND recipient_user_id = ?',
        whereArgs: [groupId, distributionId, userId],
      );

  Future<void> setOwnDistributionId(
          Transaction t, String groupId, String distributionId) =>
      t.update('groups', {'my_distribution_id': distributionId},
          where: 'group_id = ?', whereArgs: [groupId]);

  Future<void> markSkdmSent(Transaction t, String groupId,
          String distributionId, String userId, String deviceId) =>
      t.insert(
        'group_skdm_sent',
        {
          'group_id': groupId,
          'distribution_id': distributionId,
          'recipient_user_id': userId,
          'recipient_device_id': deviceId,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );

  Future<Set<String>> skdmSentDevices(
      String groupId, String distributionId) async {
    final rows = await db.query(
      'group_skdm_sent',
      columns: ['recipient_device_id'],
      where: 'group_id = ? AND distribution_id = ?',
      whereArgs: [groupId, distributionId],
    );
    return {for (final r in rows) r['recipient_device_id'] as String};
  }

  Future<void> recordRemoteSenderKey(Transaction t, String groupId,
          String senderUserId, String senderDeviceId, String distributionId) =>
      t.insert(
        'group_remote_sender_keys',
        {
          'group_id': groupId,
          'sender_user_id': senderUserId,
          'sender_device_id': senderDeviceId,
          'distribution_id': distributionId,
          'received_at': _now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

  /// Known distribution ids for ([senderUserId], [senderDeviceId]) in
  /// [groupId], newest first.
  Future<List<String>> remoteSenderKeys(DatabaseExecutor ex, String groupId,
      String senderUserId, String senderDeviceId) async {
    final rows = await ex.query(
      'group_remote_sender_keys',
      columns: ['distribution_id'],
      where: 'group_id = ? AND sender_user_id = ? AND sender_device_id = ?',
      whereArgs: [groupId, senderUserId, senderDeviceId],
      orderBy: 'received_at DESC',
    );
    return [for (final r in rows) r['distribution_id'] as String];
  }

  Future<void> upsertMemberDevice(Transaction t, String groupId, String userId,
          String deviceId, Uint8List? identityKey) =>
      t.insert(
        'group_member_devices',
        {
          'group_id': groupId,
          'user_id': userId,
          'device_id': deviceId,
          'identity_key': identityKey,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

  /// Updates the group name when a valid `rename` message arrives (or is sent).
  Future<void> updateGroupName(
      ChatWriter w, String groupId, String name, int nameVersion) async {
    await w.t.update(
      'groups',
      {'name': name, 'name_version': nameVersion},
      where: 'group_id = ?',
      whereArgs: [groupId],
    );
    w.changes.conversation(Conversation.groupConversationId(groupId));
  }

  // ---- group invites

  Future<List<GroupInviteInfo>> pendingGroupInvites() async => [
        for (final r in await db.rawQuery(
            'SELECT gi.* FROM group_invites gi '
            "WHERE gi.status = 'pending' "
            'AND NOT EXISTS (SELECT 1 FROM blocked_users b WHERE b.user_id = gi.inviter_id) '
            'ORDER BY gi.created_at DESC'))
          GroupInviteInfo.fromRow(r),
      ];

  Future<GroupInviteInfo?> groupInvite(String inviteId) async {
    final r = await db.query('group_invites',
        where: 'invite_id = ?', whereArgs: [inviteId]);
    return r.isEmpty ? null : GroupInviteInfo.fromRow(r.first);
  }

  Future<void> upsertGroupInviteIn(
    ChatWriter w, {
    required String inviteId,
    required String groupId,
    required String inviterId,
    required String inviterName,
    String? groupName,
    required String status,
    Uint8List? payload,
    required String createdAt,
  }) async {
    await w.t.insert(
      'group_invites',
      {
        'invite_id': inviteId,
        'group_id': groupId,
        'inviter_id': inviterId,
        'inviter_name': inviterName,
        'group_name': groupName,
        'status': status,
        'payload': payload,
        'created_at': createdAt,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    w.changes.invites = true;
  }

  Future<void> updateGroupInviteStatus(
      ChatWriter w, String inviteId, String status) async {
    final n = await w.t.update('group_invites', {'status': status},
        where: 'invite_id = ?', whereArgs: [inviteId]);
    if (n > 0) w.changes.invites = true;
  }

  // ---- deferred group messages (waiting for SKDM)

  Future<void> deferGroupMessage(
    Transaction t, {
    required String envelopeId,
    required String groupId,
    required int groupVersion,
    required String senderUserId,
    required String senderDeviceId,
    required String messageId,
    required int version,
    required Uint8List ciphertext,
    required String acceptedAt,
  }) =>
      t.insert(
        'group_pending_messages',
        {
          'envelope_id': envelopeId,
          'group_id': groupId,
          'group_version': groupVersion,
          'sender_user_id': senderUserId,
          'sender_device_id': senderDeviceId,
          'message_id': messageId,
          'version': version,
          'ciphertext': ciphertext,
          'accepted_at': acceptedAt,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );

  Future<List<PendingGroupMessage>> pendingGroupMessages(
          String groupId, String senderDeviceId) async =>
      [
        for (final r in await db.query(
          'group_pending_messages',
          where: 'group_id = ? AND sender_device_id = ?',
          whereArgs: [groupId, senderDeviceId],
          orderBy: 'seq ASC',
        ))
          PendingGroupMessage.fromRow(r),
      ];

  Future<List<PendingGroupMessage>> allPendingGroupMessages() async => [
        for (final r in await db.query(
          'group_pending_messages',
          orderBy: 'seq ASC',
        ))
          PendingGroupMessage.fromRow(r),
      ];

  Future<void> deletePendingGroupMessage(Transaction t, String envelopeId) =>
      t.delete('group_pending_messages',
          where: 'envelope_id = ?', whereArgs: [envelopeId]);

  /// Parked `group_event` / `group_message` envelopes in `pending_envelopes`.
  Future<List<Map<String, Object?>>> parkedGroupEnvelopes() => db.query(
        'pending_envelopes',
        where: "kind IN ('group_event', 'group_message')",
        orderBy: 'received_at ASC, rowid ASC',
      );

  Future<void> deleteParkedEnvelope(DatabaseExecutor ex, String envelopeId) =>
      ex.delete('pending_envelopes',
          where: 'envelope_id = ?', whereArgs: [envelopeId]);

  // ------------------------------------------------------------- blocks

  static const _blocksSyncedKey = 'blocks_synced';

  /// Whether `GET /v1/blocks` has completed at least once for this database.
  Future<bool> hasBlocksSynced([DatabaseExecutor? ex]) async {
    final rows = await (ex ?? db).query(
      'sync_state',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [_blocksSyncedKey],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Whether [userId] is currently blocked. Can be called inside a transaction
  /// (`w.t`) to check atomically with message writes.
  Future<bool> isBlocked(DatabaseExecutor ex, String userId) async {
    final rows = await ex.query(
      'blocked_users',
      columns: ['1'],
      where: 'user_id = ?',
      whereArgs: [userId],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Blocked users, newest first. Uses the contact's display name when
  /// available, falling back to the display name returned by the server.
  Future<List<BlockedUser>> blockedUsers() async {
    final rows = await db.rawQuery(
      'SELECT b.user_id, '
      "COALESCE(NULLIF(c.display_name, ''), b.display_name) AS display_name, "
      'b.blocked_at '
      'FROM blocked_users b '
      'LEFT JOIN contacts c ON c.user_id = b.user_id '
      'ORDER BY b.blocked_at DESC, b.user_id ASC',
    );
    return [for (final r in rows) BlockedUser.fromRow(r)];
  }

  Future<Set<String>> blockedUserIds() async {
    final rows = await db.query('blocked_users', columns: ['user_id']);
    return {for (final r in rows) r['user_id'] as String};
  }

  Future<void> upsertBlockedUser(BlockedUser user) => write((w) async {
        await w.t.insert(
          'blocked_users',
          {
            'user_id': user.userId,
            'display_name': user.displayName,
            'blocked_at': user.blockedAt.millisecondsSinceEpoch,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        w.changes.blocks = true;
        w.changes.invites = true;
        w.changes.conversation(Conversation.directId(user.userId));
      });

  Future<void> removeBlockedUser(String userId) =>
      write((w) => removeBlockedUserIn(w, userId));

  Future<bool> removeBlockedUserIn(ChatWriter w, String userId) async {
    final n = await w.t.delete(
      'blocked_users',
      where: 'user_id = ?',
      whereArgs: [userId],
    );
    if (n > 0) {
      w.changes.blocks = true;
      w.changes.invites = true;
      w.changes.conversation(Conversation.directId(userId));
    }
    return n > 0;
  }

  /// Replaces the local block list with the server snapshot and marks the list
  /// as synced for this database.
  Future<void> replaceBlockedUsers(List<BlockedUser> users) => write((w) async {
        final t = w.t;
        final before = {
          for (final r in await t.query('blocked_users', columns: ['user_id']))
            r['user_id'] as String,
        };
        await t.delete('blocked_users');
        for (final u in users) {
          await t.insert(
            'blocked_users',
            {
              'user_id': u.userId,
              'display_name': u.displayName,
              'blocked_at': u.blockedAt.millisecondsSinceEpoch,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        await t.insert(
          'sync_state',
          {'key': _blocksSyncedKey, 'value': '1'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        final after = {for (final u in users) u.userId};
        final changed = {
          ...before.difference(after),
          ...after.difference(before),
        };
        w.changes.blocks = true;
        if (changed.isNotEmpty) {
          w.changes.invites = true;
          for (final uid in changed) {
            w.changes.conversation(Conversation.directId(uid));
          }
        }
      });

  // ------------------------------------------------------------- review samples

  static const reviewSamplesSeededKey = 'review_samples_seeded';

  /// Whether local review sample chats have already been seeded for this
  /// database.
  Future<bool> hasReviewSamplesSeeded([DatabaseExecutor? ex]) async {
    final rows = await (ex ?? db).query(
      'sync_state',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [reviewSamplesSeededKey],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Whether this account has at least one active (not closed, active member)
  /// group whose local name is empty.
  Future<bool> hasUnnamedActiveGroup([DatabaseExecutor? ex]) async {
    final rows = await (ex ?? db).query(
      'groups',
      columns: ['1'],
      where: "closed = 0 AND my_role IS NOT NULL AND TRIM(name) = ''",
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Atomically seeds local review sample chats (group title if unset, direct
  /// and group sample messages, and the `sync_state` marker) in one
  /// transaction. Returns `true` if seeded, `false` if already seeded or if
  /// the review contact or active review group is missing locally.
  Future<bool> seedReviewSamples({
    required String contactUserId,
    required String groupId,
    required String groupName,
    required List<ChatMessage> directMessages,
    required List<ChatMessage> groupMessages,
    Future<void> Function(Transaction t)? onBeforeCommit,
  }) =>
      write((w) async {
        final t = w.t;
        if (await hasReviewSamplesSeeded(t)) return false;

        final contactRows = await t.query(
          'contacts',
          columns: ['user_id'],
          where: 'user_id = ? AND deleted_at IS NULL',
          whereArgs: [contactUserId],
          limit: 1,
        );
        if (contactRows.isEmpty) return false;

        final groupRows = await t.query(
          'groups',
          columns: ['name'],
          where: 'group_id = ? AND closed = 0 AND my_role IS NOT NULL',
          whereArgs: [groupId],
          limit: 1,
        );
        if (groupRows.isEmpty) return false;

        final directConvId = await ensureDirect(w, contactUserId);
        final groupConvId = await ensureGroupConversation(w, groupId);

        final currentName = (groupRows.first['name'] as String? ?? '').trim();
        if (currentName.isEmpty) {
          await t.update(
            'groups',
            {'name': groupName},
            where: 'group_id = ?',
            whereArgs: [groupId],
          );
          w.changes.conversation(groupConvId);
        }

        for (final m in directMessages) {
          if (m.conversationId != directConvId) {
            throw ArgumentError.value(
                m.conversationId, 'directMessages', 'must match $directConvId');
          }
          if (m.outgoing) {
            await saveOutgoing(w, m);
          } else {
            await insertIncoming(w, m);
          }
        }

        for (final m in groupMessages) {
          if (m.conversationId != groupConvId) {
            throw ArgumentError.value(
                m.conversationId, 'groupMessages', 'must match $groupConvId');
          }
          if (m.outgoing) {
            await saveOutgoing(w, m);
          } else {
            await insertIncoming(w, m);
          }
        }

        await t.insert(
          'sync_state',
          {'key': reviewSamplesSeededKey, 'value': '1'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );

        if (onBeforeCommit != null) {
          await onBeforeCommit(t);
        }
        return true;
      });

  // ------------------------------------------------------------- reports

  /// Incoming messages in [conversationId] eligible to attach to a report:
  /// received messages from other users with non-empty text (or caption),
  /// newest first.
  Future<List<ChatMessage>> reportableMessages(
    String conversationId, {
    String? senderUserId,
    int limit = 100,
  }) async {
    final rows = await db.query(
      'messages',
      where: senderUserId == null
          ? "conversation_id = ? AND outgoing = 0 AND status = 'received' "
              "AND body != '' AND sender_user_id IS NOT NULL"
          : "conversation_id = ? AND outgoing = 0 AND status = 'received' "
              "AND body != '' AND sender_user_id = ?",
      whereArgs: [conversationId, ?senderUserId],
      orderBy: 'seq DESC',
      limit: limit,
    );
    return _hydrateMessages(rows);
  }
}

Uint8List? _b64OrNull(Object? v) => v is String ? base64Decode(v) : null;
