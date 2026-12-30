// End-to-end check of the App Store review account flow against a real
// backend: fixed-code signup, automatic local seeding of sample messages and
// group title, sending real E2EE messages to Test Contact (single device
// without one-time prekeys) and to the review group, and normal reviewer
// actions (report, block/unblock, leave group, delete account).
// Skipped unless E2E_BASE_URL, E2E_REVIEW_EMAIL and E2E_REVIEW_CODE are set.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/auth/auth_controller.dart';
import 'package:messenger/auth/dev_passkey.dart';
import 'package:messenger/chat/chat_repository.dart';
import 'package:messenger/chat/domain/review_samples.dart';
import 'package:messenger/chat/messenger.dart';

import '../support/phone.dart';

final _reviewEmail = env['E2E_REVIEW_EMAIL'];
final _reviewCode = env['E2E_REVIEW_CODE'];

void main() {
  final Object skip = (e2eBase == null ||
          _reviewEmail == null ||
          _reviewEmail!.isEmpty ||
          _reviewCode == null ||
          _reviewCode!.isEmpty)
      ? 'set E2E_BASE_URL, E2E_REVIEW_EMAIL and E2E_REVIEW_CODE to run'
      : false;

  test(
      'review account: fixed-code signup, local samples, real 1:1 & group send, reviewer actions',
      () async {
    final passkey = DevPasskeyGateway(origin: e2eOrigin);
    final phone = Phone(passkey);
    addTearDown(phone.dispose);

    // 1. Sign up with the configured review email and fixed code (no mail).
    await phone.waitFor(AuthStage.signedOut);
    final attempt = await phone.auth.startEmail(_reviewEmail!);
    final verified = await phone.auth.verifyCode(attempt.attemptId, _reviewCode!);
    await phone.auth.createAccount(verified.registrationToken, 'App Reviewer');
    await phone.waitFor(AuthStage.ready);

    var m = await phone.messenger();

    // Wait for startup catchUp to load contacts, group, and seed samples.
    await _eventually(() async => await m.repo.hasReviewSamplesSeeded());

    final contacts = await m.repo.contacts();
    expect(contacts, hasLength(1));
    final testContact = contacts.single;
    expect(testContact.displayName, 'Test Contact');

    final groups = await m.repo.groups();
    expect(groups, hasLength(1));
    final reviewGroup = groups.single;
    expect(reviewGroup.name, ReviewSamplesService.groupName);
    expect(reviewGroup.isActiveMember, isTrue);

    final directConv = Conversation.directId(testContact.userId);
    final groupConv = Conversation.groupConversationId(reviewGroup.groupId);

    final directMsgs = await m.repo.messages(directConv, limit: 50);
    expect(directMsgs, hasLength(4));
    expect((await m.repo.chat(directConv))!.conversation.unreadCount, 0);

    final groupSamples = (await m.repo.messages(groupConv, limit: 50))
        .where((msg) => msg.status != MessageStatus.system)
        .toList();
    expect(groupSamples, hasLength(4));
    expect((await m.repo.chat(groupConv))!.conversation.unreadCount, 0);
    expect(await m.repo.outbox(), isEmpty);

    // 2. Real 1:1 E2EE message to Test Contact (single device, no one-time
    // prekeys — starts PQXDH with signed + last-resort Kyber prekey).
    final directId = await m.sendText(testContact.userId, 'Hello from review');
    await m.flushOutbox();
    expect((await m.repo.message(directId))!.status, MessageStatus.sent);

    // 3. Real E2EE group message to Test group (distributes sender key to
    // Test Contact and sends group ciphertext).
    final groupMsgId =
        await m.sendGroupText(reviewGroup.groupId, 'Hello review group');
    await m.flushOutbox();
    expect((await m.repo.message(groupMsgId))!.status, MessageStatus.sent);

    // 4. Restart: no duplicate samples, real messages and group title preserved.
    await phone.restart();
    m = await phone.messenger();
    await m.syncContacts();
    await m.syncGroups();
    expect(await m.seedReviewSamples(), isFalse);
    expect(await m.repo.hasReviewSamplesSeeded(), isTrue);
    expect((await m.repo.group(reviewGroup.groupId))!.name,
        ReviewSamplesService.groupName);
    expect((await m.repo.messages(directConv, limit: 50)), hasLength(5));
    final groupAfterRestart = (await m.repo.messages(groupConv, limit: 50))
        .where((msg) => msg.status != MessageStatus.system)
        .toList();
    expect(groupAfterRestart, hasLength(5));

    // 5. Reviewer actions: report a sample message, block/unblock, leave group,
    // delete account.
    final reportable = await m.repo.reportableMessages(
      directConv,
      senderUserId: testContact.userId,
    );
    expect(reportable, isNotEmpty);
    final report = await m.submitReport(ReportSubmission.create(
      targetUserId: testContact.userId,
      reason: ReportReason.other,
      comment: 'Review test report',
      messages: [
        ReportMessageItem.fromChatMessage(
          reportable.first,
          senderUserId: testContact.userId,
          senderName: testContact.displayName,
        ),
      ],
    ));
    expect(report.reportId, greaterThan(0));

    await m.blockUser(testContact.userId);
    expect(await m.repo.isBlocked(m.repo.db, testContact.userId), isTrue);
    await m.unblockUser(testContact.userId);
    expect(await m.repo.isBlocked(m.repo.db, testContact.userId), isFalse);

    await m.leaveGroup(reviewGroup.groupId);
    expect((await m.repo.group(reviewGroup.groupId))!.isActiveMember, isFalse);
    // Samples are not deleted when leaving the group.
    final groupAfterLeave = (await m.repo.messages(groupConv, limit: 50))
        .where((msg) => msg.status != MessageStatus.system)
        .toList();
    expect(groupAfterLeave, hasLength(5));
    // Server omits `review` once the user leaves the review group.
    final meAfterLeave = await phone.api.authGet('/v1/me');
    expect(meAfterLeave.containsKey('review'), isFalse);

    // Delete the review account cleanly.
    await phone.auth.deleteAccount();
    await phone.waitFor(AuthStage.signedOut);
    await expectLater(
      phone.api.authGet('/v1/me'),
      throwsA(isA<ApiException>()),
    );
  }, skip: skip);
}

Future<void> _eventually(Future<bool> Function() check) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (DateTime.now().isBefore(deadline)) {
    if (await check()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  expect(await check(), isTrue);
}
