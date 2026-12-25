// End-to-end 1:1 messaging against a real backend (see server_e2e_test.dart
// for how to run). Skipped unless E2E_BASE_URL is set.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/auth/dev_passkey.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/messenger.dart';
import 'package:messenger/chat/push.dart';
import 'package:messenger/crypto/prekey_maintainer.dart';
import 'package:messenger/crypto/native/api/signal.dart' show hasSpqrRatchet;

import '../support/phone.dart';

void main() {
  final skip = e2eBase == null ? 'set E2E_BASE_URL to run' : false;

  test('invite, encrypted chat, restart, contact moves to a new phone',
      () async {
    // Alice keeps the WebSocket open and never fetches by hand: her messages
    // must arrive through the `inbox` signal. Bob fetches explicitly.
    // Alice rotates her signed and last-resort prekeys on every key check
    // (start, reconnect, each PreKey message she receives), so the chat below
    // runs across rotations and Bob's new phone starts its session on
    // rotated keys.
    final alicePasskey = DevPasskeyGateway(origin: e2eOrigin);
    final alice = Phone(alicePasskey,
        live: true, prekeyPolicy: const PrekeyPolicy(rotateEvery: Duration.zero));
    final bobPush = _TestPushGateway(const PushToken('fcm', 'e2e-bob-fcm-1'));
    addTearDown(bobPush.close);
    final bobPasskey = DevPasskeyGateway(origin: e2eOrigin);
    final bob = Phone(bobPasskey, push: bobPush);
    addTearDown(alice.dispose);
    addTearDown(bob.dispose);
    await alice.signUp(uniqueEmail('alice'), 'Алиса');
    final aliceHandle = alicePasskey.lastCreatedUserHandle!;
    await bob.signUp(uniqueEmail('bob'), 'Боб');
    final mA = await alice.messenger();
    var mB = await bob.messenger();

    // ---- invite: Alice shows a code, Bob redeems it.
    final invite = await mA.createInvite();
    final aliceForBob = await mB.redeemInvite(invite.token);
    expect(aliceForBob.userId, alice.userId);
    expect(aliceForBob.displayName, 'Алиса');
    // Alice learns about Bob from the contact_added signal.
    await _eventually(() async => (await mA.repo.contact(bob.userId)) != null);

    // ---- first message: Bob claims Alice's keys (PQXDH with her Kyber
    // prekey from the server), Alice decrypts.
    final firstId = await mB.sendText(alice.userId, 'привет');
    await mB.flushOutbox();
    expect((await mB.repo.message(firstId))!.status, MessageStatus.sent);
    final got = await alice.waitForMessage(bob.userId, (m) => m.id == firstId);
    expect(got.body, 'привет');
    expect(got.status, MessageStatus.received);
    expect(got.readAt, isNull);
    // Both sides run the post-quantum ratchet (SPQR).
    final bobSession = await mB.store.rawSession(alice.state.deviceId!);
    final aliceSession = await mA.store.rawSession(bob.state.deviceId!);
    expect(hasSpqrRatchet(sessionBytes: bobSession!), isTrue);
    expect(hasSpqrRatchet(sessionBytes: aliceSession!), isTrue);

    // ---- read receipts: Alice reads Bob's message, Bob sees it marked read.
    await mA.markRead(bob.userId);
    await mA.flushOutbox();
    expect((await mA.repo.message(firstId))!.readAt, isNotNull);
    expect(await mB.fetchInbox(), 0); // receipt is not counted as a visible message
    expect((await mB.repo.message(firstId))!.status, MessageStatus.read);

    // ---- symmetric opt-out: Bob disables read receipts.
    await mB.setReadReceiptsEnabled(false);
    final aMsgId = await mA.sendText(bob.userId, 'прочитаешь?');
    await mA.flushOutbox();
    expect(await mB.fetchInbox(), 1);
    await mB.markRead(alice.userId);
    await mB.flushOutbox();
    // Alice does not receive a read receipt.
    await mA.fetchInbox();
    expect((await mA.repo.message(aMsgId))!.status, MessageStatus.sent);
    // Symmetric: Bob also ignores incoming read receipts while disabled.
    final bMsgId = await mB.sendText(alice.userId, 'без галочек');
    await mB.flushOutbox();
    await alice.waitForMessage(bob.userId, (m) => m.id == bMsgId);
    await mA.markRead(bob.userId);
    await mA.flushOutbox();
    expect(await mB.fetchInbox(), 0);
    expect((await mB.repo.message(bMsgId))!.status, MessageStatus.sent);

    // ---- replies both ways (ratchet steps).
    for (var i = 0; i < 3; i++) {
      await mA.sendText(bob.userId, 'ответ $i');
      await mA.flushOutbox();
      expect(await mB.fetchInbox(), 1);
      await mB.sendText(alice.userId, 'ещё $i');
      await mB.flushOutbox();
      await alice.waitForMessage(bob.userId, (m) => m.body == 'ещё $i');
    }
    final bobView = await mB.repo.messages(Conversation.directId(alice.userId), limit: 200);
    expect(bobView.where((m) => !m.outgoing).map((m) => m.body),
        containsAll(['ответ 0', 'ответ 1', 'ответ 2']));
    // Nothing left on the server for Bob.
    expect(await mB.fetchInbox(), 0);

    // ---- one-time prekeys: Alice claims most of Bob's keys (as if 85 new
    // contacts started chats); after Bob's next start the client has topped
    // them up again on the server.
    Future<Map<String, dynamic>> bobCount() => bob.api.authGet('/v1/keys/count');
    final before = await bobCount();
    for (var i = 0; i < 85; i++) {
      await alice.api.authPost('/v1/keys/claim', {'user_id': bob.userId});
      // Below the server's per-user rate limit (20/s).
      await Future<void>.delayed(const Duration(milliseconds: 70));
    }
    final drained = await bobCount();
    expect(drained['one_time_prekeys'], before['one_time_prekeys'] - 85);
    expect(drained['pq_one_time_prekeys'], before['pq_one_time_prekeys'] - 85);
    expect(drained['one_time_prekeys'], lessThan(20));

    // ---- restart: history, sessions and settings survive closing the app.
    await bob.restart();
    mB = await bob.messenger();
    expect(mB.readReceiptsEnabled, isFalse);
    expect((await mB.repo.messages(Conversation.directId(alice.userId), limit: 200)).length, bobView.length);
    await _eventually(() async => (await bobCount())['one_time_prekeys'] == 100);
    expect((await bobCount())['pq_one_time_prekeys'], 100);

    // ---- push signal wakes up inbox fetch without WebSocket.
    final pushMsgId = await mA.sendText(bob.userId, 'по пушу');
    await mA.flushOutbox();
    bobPush.signal();
    await bob.waitForMessage(alice.userId, (m) => m.id == pushMsgId);
    // Explicit push token delete against the real server succeeds.
    await bob.api.authDelete('/v1/devices/push-token');
    await mB.sendText(alice.userId, 'после перезапуска');
    await mB.flushOutbox();
    await alice.waitForMessage(
        bob.userId, (m) => m.body == 'после перезапуска');

    // ---- Alice's keys were rotated (each check rotates them for her).
    await _eventually(() async => (await mA.store.pendingKeyUpload()) == null);
    final aliceSigned = await mA.repo.db
        .rawQuery('SELECT MAX(id) AS id FROM signed_prekeys');
    expect(aliceSigned.single['id'], greaterThan(1));

    // ---- Bob moves to a new phone (same synced passkey).
    final bob2 = Phone(bobPasskey);
    addTearDown(bob2.dispose);
    await bob2.waitFor(AuthStage.signedOut);
    await bob2.auth.signIn();
    await bob2.waitFor(AuthStage.deviceConflict);
    await bob2.auth.replaceDevice();
    await bob2.waitFor(AuthStage.ready);
    final mB2 = await bob2.messenger();

    // The server queued a key_change entry for Alice (Б-18): it is handled
    // like the identity_changed signal (warning before any send) and ACKed,
    // not parked as an unknown kind.
    await _eventually(
        () async => (await mA.repo.contact(bob.userId))!.keyChanged);
    await mA.fetchInbox();
    expect(
        await mA.repo.db.query('pending_envelopes',
            where: 'kind = ?', whereArgs: ['key_change']),
        isEmpty);
    final left = await alice.api.authGet('/v1/inbox');
    expect(
        (left['envelopes'] as List).where((e) => (e as Map)['kind'] == 'key_change'),
        isEmpty);

    // Alice's message is held: Bob's key changed, Alice must confirm first.
    final heldId = await mA.sendText(bob.userId, 'ты где?');
    await mA.flushOutbox();
    await _eventually(() async =>
        (await mA.repo.message(heldId))!.status == MessageStatus.blocked);
    expect((await mA.repo.contact(bob.userId))!.keyChanged, isTrue);

    await mA.confirmKeyChange(bob.userId,
        seen: (await mA.repo.contact(bob.userId))!);
    await mA.flushOutbox();
    expect((await mA.repo.message(heldId))!.status, MessageStatus.sent);
    expect((await mA.repo.contact(bob.userId))!.keyChanged, isFalse);

    // A new PQXDH session with the new phone.
    final toNewPhone = await mA.store.rawSession(bob2.state.deviceId!);
    expect(hasSpqrRatchet(sessionBytes: toNewPhone!), isTrue);

    // The new phone has no history but decrypts what is sent to it now.
    await mB2.syncContacts();
    expect(await mB2.fetchInbox(), 1);
    final onNewPhone = await mB2.repo.messages(Conversation.directId(alice.userId), limit: 200);
    expect(onNewPhone.single.body, 'ты где?');

    // Bob's new phone has no session with Alice: it claims her current
    // bundle, with the rotated signed and last-resort prekeys.
    final aliceClaim = await bob2.api
        .authPost('/v1/keys/claim', {'user_id': alice.userId});
    final aliceBundle = (aliceClaim['devices'] as List).single as Map;
    expect(aliceBundle['device_id'], alice.state.deviceId);
    expect((aliceBundle['signed_prekey'] as Map)['key_id'], greaterThan(1));
    await mB2.sendText(alice.userId, 'на новом телефоне');
    await mB2.flushOutbox();
    await alice.waitForMessage(
        bob.userId, (m) => m.body == 'на новом телефоне');
    await mA.sendText(bob.userId, 'вижу');
    await mA.flushOutbox();
    expect(await mB2.fetchInbox(), 1);

    // ---- 3rd account (Carol): auth sign-up, refresh, sign-out/in, replace
    // device, old session revoked — total signups across the suite stays 3.
    final carolPasskey = DevPasskeyGateway(origin: e2eOrigin);
    final carolEmail = uniqueEmail('carol');
    final carol1 = Phone(carolPasskey);
    addTearDown(carol1.dispose);
    await carol1.signUp(carolEmail, 'Карол');
    final carolDev1 = carol1.state.deviceId!;
    final carolMe = await carol1.api.authGet('/v1/me');
    expect(carolMe['email'], carolEmail);
    expect(carolMe['display_name'], 'Карол');
    expect(carolMe['device_id'], carolDev1);
    expect((await carol1.api.refresh()).deviceId, carolDev1);
    await carol1.auth.signOut();
    await carol1.waitFor(AuthStage.signedOut);
    await carol1.auth.signIn();
    expect((await carol1.waitFor(AuthStage.ready)).deviceId, carolDev1);

    final carol2 = Phone(carolPasskey);
    addTearDown(carol2.dispose);
    await carol2.waitFor(AuthStage.signedOut);
    await carol2.auth.signIn();
    await carol2.waitFor(AuthStage.deviceConflict);
    await carol2.auth.replaceDevice();
    final carolDev2 = (await carol2.waitFor(AuthStage.ready)).deviceId!;
    expect(carolDev2, isNot(carolDev1));
    await expectLater(
      carol1.api.authGet('/v1/me'),
      throwsA(isA<ApiException>()
          .having((e) => e.isSessionTerminal, 'terminal', isTrue)),
    );
    final mC2 = await carol2.messenger();

    // ---- Groups E2EE (Ф-11 + Ф-12): Alice creates a group, invites Bob and
    // Carol; Bob accepts, Carol declines; exchange text, offline catch-up in
    // order, rename, re-invite Carol, then remove Carol (sender key rotation).
    final carolContactInv = await mA.createInvite();
    await mC2.redeemInvite(carolContactInv.token);
    await _eventually(() async => (await mA.repo.contact(carol2.userId)) != null);

    // ---- first message while offline (no session yet): Carol queues a text
    // to Alice with no network, then comes back online and flushOutbox claims
    // Alice's PQXDH keys, encrypts, and delivers it.
    carol2.offline = true;
    final offlineFirstId = await mC2.sendText(alice.userId, 'офлайн-привет');
    await mC2.flushOutbox();
    expect((await mC2.repo.message(offlineFirstId))!.status,
        MessageStatus.pending);
    expect(await mC2.repo.outbox(), isEmpty);
    carol2.offline = false;
    await mC2.flushOutbox();
    expect(
        (await mC2.repo.message(offlineFirstId))!.status, MessageStatus.sent);
    final gotOffline =
        await alice.waitForMessage(carol2.userId, (m) => m.id == offlineFirstId);
    expect(gotOffline.body, 'офлайн-привет');

    final group = await mA.createGroup('Команда');
    final gid = group.groupId;
    final gConvId = Conversation.groupConversationId(gid);
    await mA.inviteToGroup(gid, bob.userId);
    await mA.inviteToGroup(gid, carol2.userId);

    // Bob sees the invite with decrypted group name and accepts.
    await mB2.syncGroupInvites();
    final bobInvites = await mB2.repo.pendingGroupInvites();
    expect(bobInvites, hasLength(1));
    expect(bobInvites.single.groupName, 'Команда');
    await mB2.respondGroupInvite(bobInvites.single.inviteId, accept: true);
    expect((await mB2.repo.group(gid))!.name, 'Команда');

    // Carol sees the invite with decrypted group name and declines.
    await mC2.syncGroupInvites();
    final carolInvites = await mC2.repo.pendingGroupInvites();
    expect(carolInvites, hasLength(1));
    expect(carolInvites.single.groupName, 'Команда');
    await mC2.respondGroupInvite(carolInvites.single.inviteId, accept: false);
    expect(await mC2.repo.group(gid), isNull);

    // Alice catches up on Bob's join.
    await _eventually(() async => (await mA.repo.groupMembers(gid)).length == 2);

    // Exchange group text messages (sender keys + SKDM).
    final gm1 = await mA.sendGroupText(gid, 'всем привет');
    await mA.flushOutbox();
    expect((await mA.repo.message(gm1))!.status, MessageStatus.sent);

    await mB2.fetchInbox();
    expect((await mB2.repo.message(gm1))!.body, 'всем привет');

    final gm2 = await mB2.sendGroupText(gid, 'привет из группы');
    await mB2.flushOutbox();
    await _eventually(() async => (await mA.repo.message(gm2)) != null);
    expect((await mA.repo.message(gm2))!.body, 'привет из группы');

    // Offline catch-up in order: Bob does not fetch while Alice sends 2 texts.
    final off1 = await mA.sendGroupText(gid, 'офлайн 1');
    final off2 = await mA.sendGroupText(gid, 'офлайн 2');
    await mA.flushOutbox();
    expect(await mB2.fetchInbox(), 2);
    final bobGroupMsgs = await mB2.repo.messages(gConvId);
    final texts = bobGroupMsgs
        .where((m) => m.status == MessageStatus.received)
        .map((m) => m.body)
        .toList();
    expect(texts.sublist(0, 2), ['офлайн 2', 'офлайн 1']);
    expect((await mB2.repo.message(off1))!.seq,
        lessThan((await mB2.repo.message(off2))!.seq!));

    // Rename by owner.
    await mA.renameGroup(gid, 'Новая команда');
    await mA.flushOutbox();
    await mB2.fetchInbox();
    expect((await mB2.repo.group(gid))!.name, 'Новая команда');

    // Invite Carol again and she accepts (Bob and Carol are NOT contacts).
    await mA.inviteToGroup(gid, carol2.userId);
    await mC2.syncGroupInvites();
    final carolInv2 = (await mC2.repo.pendingGroupInvites()).single;
    await mC2.respondGroupInvite(carolInv2.inviteId, accept: true);
    await _eventually(() async => (await mA.repo.groupMembers(gid)).length == 3);
    await mB2.fetchInbox();
    expect((await mB2.repo.groupMembers(gid)).length, 3);

    // Alice sends a message while Carol is a member: both Bob and Carol read it.
    final gm3 = await mA.sendGroupText(gid, 'для троих');
    await mA.flushOutbox();
    await mB2.fetchInbox();
    await mC2.fetchInbox();
    expect((await mB2.repo.message(gm3))!.body, 'для троих');
    expect((await mC2.repo.message(gm3))!.body, 'для троих');

    // Bob (not a contact of Carol) sends a message: Carol decrypts via TOFU SKDM.
    final gmBob = await mB2.sendGroupText(gid, 'от Боба не-контакту');
    await mB2.flushOutbox();
    await mC2.fetchInbox();
    expect((await mC2.repo.message(gmBob))!.body, 'от Боба не-контакту');

    // Alice removes Carol → sender key rotates!
    final distBeforeRemove = (await mA.repo.group(gid))!.myDistributionId!;
    await mA.removeGroupMember(gid, carol2.userId);
    expect((await mA.repo.group(gid))!.myDistributionId, isNull);

    final gmSecret = await mA.sendGroupText(gid, 'секрет после исключения');
    await mA.flushOutbox();
    final distAfterRemove = (await mA.repo.group(gid))!.myDistributionId!;
    expect(distAfterRemove, isNot(distBeforeRemove));

    // Bob receives the removal, new SKDM, and decrypts the new message.
    await mB2.fetchInbox();
    expect((await mB2.repo.message(gmSecret))!.body, 'секрет после исключения');

    // Carol receives her removal event and does NOT receive the new message.
    await mC2.fetchInbox();
    expect((await mC2.repo.group(gid))!.myRole, isNull);
    expect(await mC2.repo.message(gmSecret), isNull);

    // ---- Attachments E2EE (Ф-09 + Ф-10): 1:1 and group file + JPEG image
    // using existing Alice & Bob accounts (no extra signups).
    final attTmp = await Directory.systemTemp.createTemp('e2e_att_');
    addTearDown(() => attTmp.delete(recursive: true));

    // 1. Small binary file 1:1 (Alice -> Bob).
    final docSrc = File('${attTmp.path}/report.bin');
    final docBytes = Uint8List.fromList(List.generate(70000, (i) => (i * 17 + 3) & 0xFF));
    await docSrc.writeAsBytes(docBytes);
    final docMsgId = await mA.sendAttachment(
      bob.userId,
      sourcePath: docSrc.path,
      originalName: 'report.bin',
      mime: 'application/octet-stream',
      kind: AttachmentKind.file,
      caption: 'отчёт',
    );
    await mA.flushOutbox();
    expect((await mA.repo.message(docMsgId))!.status, MessageStatus.sent);

    expect(await mB2.fetchInbox(), 1);
    final bobDocMsg = (await mB2.repo.message(docMsgId))!;
    expect(bobDocMsg.body, 'отчёт');
    expect(bobDocMsg.attachment, isNotNull);
    expect(bobDocMsg.attachment!.transferState, AttachmentTransferState.remote);
    final bobDocDownloaded = await mB2.downloadAttachment(docMsgId);
    expect(bobDocDownloaded.transferState, AttachmentTransferState.downloaded);
    final bobDocPlain = await mB2.decryptAttachmentToPreview(docMsgId);
    expect(await bobDocPlain.readAsBytes(), docBytes);
    await mB2.deletePreviewFile(bobDocPlain.path);

    // 2. JPEG image with GPS EXIF in group (Bob -> Alice).
    final imgSrc = File('${attTmp.path}/photo.jpg');
    final gpsBytes = utf8.encode('Exif\x00\x00GPS_E2E_SECRET');
    final jpgBytes = <int>[
      0xFF, 0xD8, // SOI
      0xFF, 0xE1, (gpsBytes.length + 2) >> 8, (gpsBytes.length + 2) & 0xFF,
      ...gpsBytes,
      0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00, 0x00,
      0xFF, 0xD9, // EOI
    ];
    await imgSrc.writeAsBytes(jpgBytes);
    final grpImgId = await mB2.sendGroupAttachment(
      gid,
      sourcePath: imgSrc.path,
      originalName: 'photo.jpg',
      mime: 'image/jpeg',
      kind: AttachmentKind.image,
      caption: 'фото в группу',
    );
    await mB2.flushOutbox();
    expect((await mB2.repo.message(grpImgId))!.status, MessageStatus.sent);

    await _eventually(() async => (await mA.repo.message(grpImgId)) != null);
    // Small image auto-downloads or downloads cleanly on demand.
    final aliceImgDownloaded = await mA.downloadAttachment(grpImgId);
    expect(aliceImgDownloaded.transferState, AttachmentTransferState.downloaded);
    final aliceImgPlain = await mA.decryptAttachmentToPreview(grpImgId);
    final aliceImgBytes = await aliceImgPlain.readAsBytes();
    expect(aliceImgBytes.sublist(0, 2), [0xFF, 0xD8]);
    expect(aliceImgBytes.sublist(aliceImgBytes.length - 2), [0xFF, 0xD9]);
    expect(utf8.decode(aliceImgBytes, allowMalformed: true),
        isNot(contains('GPS_E2E_SECRET')));
    await mA.deletePreviewFile(aliceImgPlain.path);

    // 3. Small file in group (Alice -> Bob).
    final grpDocId = await mA.sendGroupAttachment(
      gid,
      sourcePath: docSrc.path,
      originalName: 'group_doc.bin',
      mime: 'application/octet-stream',
      kind: AttachmentKind.file,
    );
    await mA.flushOutbox();
    await mB2.fetchInbox();
    final bobGrpDoc = await mB2.downloadAttachment(grpDocId);
    expect(bobGrpDoc.transferState, AttachmentTransferState.downloaded);
    final bobGrpPlain = await mB2.decryptAttachmentToPreview(grpDocId);
    expect(await bobGrpPlain.readAsBytes(), docBytes);
    await mB2.deletePreviewFile(bobGrpPlain.path);

    // 4. Offline attachment followed by text (Alice -> Bob): queued in order
    // while offline, uploaded and delivered in strict order once online.
    alice.offline = true;
    final offAttId = await mA.sendAttachment(
      bob2.userId,
      sourcePath: docSrc.path,
      originalName: 'offline_doc.bin',
      mime: 'application/octet-stream',
      kind: AttachmentKind.file,
      caption: 'офлайн-файл',
    );
    final offTextId = await mA.sendText(bob2.userId, 'текст после офлайн-файла');
    expect((await mA.repo.message(offAttId))!.status, MessageStatus.pending);
    expect((await mA.repo.message(offTextId))!.status, MessageStatus.pending);

    alice.offline = false;
    await mA.flushOutbox();
    await mA.waitForBackgroundUploads();
    expect((await mA.repo.message(offAttId))!.status, MessageStatus.sent);
    expect((await mA.repo.message(offTextId))!.status, MessageStatus.sent);

    await mB2.fetchInbox();
    final bobOffAtt = (await mB2.repo.message(offAttId))!;
    final bobOffText = (await mB2.repo.message(offTextId))!;
    expect(bobOffAtt.seq!, lessThan(bobOffText.seq!));
    final bobOffDownloaded = await mB2.downloadAttachment(offAttId);
    expect(bobOffDownloaded.transferState, AttachmentTransferState.downloaded);
    final bobOffPlain = await mB2.decryptAttachmentToPreview(offAttId);
    expect(await bobOffPlain.readAsBytes(), docBytes);
    await mB2.deletePreviewFile(bobOffPlain.path);

    // ---- blocking & reporting: Bob blocks Alice, Alice's direct
    // and group messages are hidden while ACKed, then Bob unblocks Alice and
    // new messages arrive; Bob files an abuse report and retries idempotently.
    await mB2.blockUser(alice.userId);
    expect(await mB2.repo.isBlocked(mB2.repo.db, alice.userId), isTrue);

    final blockedDirectId = await mA.sendText(bob2.userId, 'скрытое личное');
    await mA.flushOutbox();
    final blockedGroupId = await mA.sendGroupText(gid, 'скрытое в группе');
    await mA.flushOutbox();

    expect(await mB2.fetchInbox(), 0);
    expect(await mB2.repo.message(blockedDirectId), isNull);
    expect(await mB2.repo.message(blockedGroupId), isNull);

    // Unblock Alice: messages sent during block stay hidden, new ones arrive.
    await mB2.unblockUser(alice.userId);
    expect(await mB2.repo.isBlocked(mB2.repo.db, alice.userId), isFalse);
    expect(await mB2.repo.message(blockedDirectId), isNull);
    expect(await mB2.repo.message(blockedGroupId), isNull);

    final afterUnblockId = await mA.sendText(bob2.userId, 'после разблокировки');
    await mA.flushOutbox();
    expect(await mB2.fetchInbox(), 1);
    expect((await mB2.repo.message(afterUnblockId))?.body, 'после разблокировки');

    final afterUnblockGrpId =
        await mA.sendGroupText(gid, 'в группе после разблокировки');
    await mA.flushOutbox();
    expect(await mB2.fetchInbox(), 1);
    expect((await mB2.repo.message(afterUnblockGrpId))?.body,
        'в группе после разблокировки');

    // Report Alice with a message and retry with the exact same client_report_id.
    final reportedMsg = (await mB2.repo.message(afterUnblockId))!;
    final submission = ReportSubmission.create(
      targetUserId: alice.userId,
      reason: ReportReason.spam,
      comment: 'e2e test report',
      messages: [
        ReportMessageItem.fromChatMessage(
          reportedMsg,
          senderUserId: alice.userId,
          senderName: 'Алиса',
        ),
      ],
    );
    final r1 = await mB2.submitReport(submission);
    final r2 = await mB2.submitReport(submission);
    expect(r2.reportId, r1.reportId);

    // ---- per-account storage on one phone: Alice signs out, Dave registers
    // on the same phone, Bob writes to both; returning to Alice (and back to
    // Dave) binds the same device and keys with no key-change warning and
    // delivers undelivered messages.
    final aliceId = alice.userId;
    final aliceDeviceBefore = alice.state.deviceId!;
    await alice.auth.signOut();
    await alice.waitFor(AuthStage.signedOut);

    // Dave registers on the same physical phone (same kv, dir, passkey store).
    await alice.signUp(uniqueEmail('dave'), 'Дэйв');
    final daveHandle = alicePasskey.lastCreatedUserHandle!;
    final daveId = alice.userId;
    final daveDeviceId = alice.state.deviceId!;
    expect(daveId, isNot(aliceId));
    expect(daveDeviceId, isNot(aliceDeviceBefore));
    final mD = await alice.messenger();

    final daveInvite = await mD.createInvite();
    await mB2.redeemInvite(daveInvite.token);
    await _eventually(() async => (await mD.repo.contact(bob2.userId)) != null);

    // While Dave is signed in on the phone, Bob writes to both Alice and Dave.
    final whileAwayForAlice =
        await mB2.sendText(aliceId, 'пока ты выходила');
    await mB2.flushOutbox();
    final forDave1 = await mB2.sendText(daveId, 'привет дэйв');
    await mB2.flushOutbox();
    final gotDave1 =
        await alice.waitForMessage(bob2.userId, (m) => m.id == forDave1);
    expect(gotDave1.body, 'привет дэйв');

    // Dave signs out; Bob sends another message to Dave.
    await alice.auth.signOut();
    await alice.waitFor(AuthStage.signedOut);
    final forDave2 = await mB2.sendText(daveId, 'ждёт дэйва');
    await mB2.flushOutbox();

    // Alice signs back in on the same phone -> straight to ready, same device,
    // receives Bob's message, history intact, no key-change warning for Bob.
    alicePasskey.preferredUserHandle = aliceHandle;
    await alice.auth.signIn();
    await alice.waitFor(AuthStage.ready);
    expect(alice.userId, aliceId);
    expect(alice.state.deviceId, aliceDeviceBefore);
    final mA2 = await alice.messenger();
    final gotAliceAway = await alice.waitForMessage(
        bob2.userId, (m) => m.id == whileAwayForAlice);
    expect(gotAliceAway.body, 'пока ты выходила');
    expect((await mA2.repo.message(afterUnblockId))?.body,
        'после разблокировки');
    // Alice replies to Bob; Bob decrypts cleanly with no key-change warning.
    final aliceBackReply = await mA2.sendText(bob2.userId, 'я вернулась');
    await mA2.flushOutbox();
    expect(await mB2.fetchInbox(), 1);
    expect((await mB2.repo.message(aliceBackReply))?.body, 'я вернулась');
    expect((await mB2.repo.contact(aliceId))!.needsConfirmation, isFalse);

    // Switch to Dave again -> straight to ready, same device, receives forDave2.
    await alice.auth.signOut();
    await alice.waitFor(AuthStage.signedOut);
    alicePasskey.preferredUserHandle = daveHandle;
    await alice.auth.signIn();
    await alice.waitFor(AuthStage.ready);
    expect(alice.userId, daveId);
    expect(alice.state.deviceId, daveDeviceId);
    final gotDave2 =
        await alice.waitForMessage(bob2.userId, (m) => m.id == forDave2);
    expect(gotDave2.body, 'ждёт дэйва');
    expect((await mB2.repo.contact(daveId))!.needsConfirmation, isFalse);

    // Return to Alice so the account deletion check below deletes Alice while
    // verifying Dave's per-account storage on the same phone stays intact.
    await alice.auth.signOut();
    await alice.waitFor(AuthStage.signedOut);
    alicePasskey.preferredUserHandle = aliceHandle;
    await alice.auth.signIn();
    await alice.waitFor(AuthStage.ready);

    // ---- account deletion: Alice deletes her account, Bob receives
    // account_deleted, keeps history, and sending to Alice is closed.
    expect(await alice.auth.deleteAccount(), isTrue);
    expect(alice.state.stage, AuthStage.signedOut);
    expect(alice.state.signedOutReason, SignedOutReason.accountDeleted);
    expect(
      File('${alice.dir.path}/messenger_$aliceId.db').existsSync(),
      isFalse,
    );
    expect(await alice.kv.read('db.key.$aliceId'), isNull);
    expect(await alice.kv.read('auth.device.$aliceId'), isNull);
    expect(await alice.kv.read('e2ee.keys.active.$aliceId'), isNull);
    expect(await alice.kv.read('auth.pending_deletion'), isNull);
    // Dave's per-account data on the same phone is untouched.
    expect(
      File('${alice.dir.path}/messenger_$daveId.db').existsSync(),
      isTrue,
    );
    expect(await alice.kv.read('db.key.$daveId'), isNotNull);
    expect(await alice.kv.read('auth.device.$daveId'), isNotNull);
    expect(await alice.kv.read('e2ee.keys.active.$daveId'), isNotNull);

    await mB2.fetchInbox();
    final deletedAlice = (await mB2.repo.contact(aliceId))!;
    expect(deletedAlice.isDeleted, isTrue);
    expect(deletedAlice.needsConfirmation, isFalse);
    // Existing history with Alice remains readable on Bob's phone.
    expect((await mB2.repo.message(offTextId))!.body,
        'текст после офлайн-файла');
    // Sending to Alice is now blocked locally.
    await expectLater(
      mB2.sendText(aliceId, 'после удаления'),
      throwsA(isA<SendBlocked>()
          .having((e) => e.reason, 'reason', 'account_deleted')),
    );

    // ---- database loss with intact secure storage: Bob's DB file is
    // deleted while his secure storage stays; on next start the client
    // replaces all one-time prekeys on the real server, and Dave starting a
    // fresh session decrypts on the first try.
    alicePasskey.preferredUserHandle = daveHandle;
    await alice.auth.signIn();
    await alice.waitFor(AuthStage.ready);
    final mDave = await alice.messenger();

    final bob2UserId = bob2.userId;
    await bob2.restart(beforeBoot: () {
      for (final f in bob2.dir.listSync()) {
        if (f.path.contains('messenger_$bob2UserId.db')) {
          f.deleteSync(recursive: true);
        }
      }
    });
    final mB2Lost = await bob2.messenger();
    await _eventually(() async =>
        !(await mB2Lost.store.needsOneTimePrekeyReplace()) &&
        (await mB2Lost.store.pendingKeyUpload()) == null);
    final countAfterReplace = await bob2.api.authGet('/v1/keys/count');
    expect(countAfterReplace['one_time_prekeys'], 100);
    expect(countAfterReplace['pq_one_time_prekeys'], 100);

    await mB2Lost.syncContacts();
    // Force Dave to establish a brand new PQXDH session via /v1/keys/claim.
    await mDave.repo.db.delete('sessions',
        where: 'address = ?', whereArgs: ['${bob2.state.deviceId}.1']);
    final afterLossId = await mDave.sendText(bob2.userId, 'после потери базы');
    await mDave.flushOutbox();
    expect((await mDave.repo.message(afterLossId))!.status, MessageStatus.sent);

    expect(await mB2Lost.fetchInbox(), 1);
    expect((await mB2Lost.repo.message(afterLossId))!.body, 'после потери базы');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));
}

Future<void> _eventually(Future<bool> Function() check) async {
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (!await check()) {
    if (DateTime.now().isAfter(deadline)) throw StateError('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
}

class _TestPushGateway extends PushGateway {
  _TestPushGateway(this.token);
  final PushToken token;
  final _refreshes = StreamController<PushToken>.broadcast();
  final _signals = StreamController<void>.broadcast();

  void signal() => _signals.add(null);

  @override
  Future<PushToken?> getToken() async => token;

  @override
  Stream<PushToken> get onTokenRefresh => _refreshes.stream;

  @override
  Stream<void> get onInboxSignal => _signals.stream;

  Future<void> close() async {
    await _refreshes.close();
    await _signals.close();
  }
}
