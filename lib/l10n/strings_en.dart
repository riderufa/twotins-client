import 'strings.dart';

class StringsEn extends S {
  const StringsEn();

  @override
  String get appName => 'TwoTins';
  @override
  String get tagline =>
      'Messages are encrypted on your phone. The server cannot read them.';
  @override
  String get retry => 'Try again';
  @override
  String get cancel => 'Cancel';
  @override
  String get signOut => 'Sign out';
  @override
  String get startupStorageErrorTitle => 'Could not open secure storage';
  @override
  String get startupStorageErrorBody =>
      "Couldn't access secure storage. Unlock the phone and try again.";
  @override
  String get startupResetDataAction => 'Reset data on this device';
  @override
  String get startupResetDataTitle => 'Reset data on this device?';
  @override
  String get startupResetDataBody =>
      'All messages and encryption keys on this phone will be deleted. '
      'You will need to sign in again, and your contacts will see a security '
      'key change.';
  @override
  String get startupResetDataConfirm => 'Reset data';

  @override
  String get signInWithPasskey => 'Sign in with passkey';
  @override
  String get signInTryAgain => 'Try again';
  @override
  String get signInHelpTitle => "Can't find your passkey?";
  @override
  String get signInHelpWhereApple =>
      'Your passkey is saved in iCloud Keychain. Sign in to the same Apple ID '
      'on this device and make sure iCloud Keychain is turned on in Apple ID '
      'settings.';
  @override
  String get signInHelpWhereGoogle =>
      'Your passkey is saved in a password manager, such as Google Password '
      'Manager. Sign in to the same Google account or password manager on '
      'this phone.';
  @override
  String get signInHelpWhereOther =>
      'Your passkey is saved in a password manager, such as iCloud Keychain '
      'or Google Password Manager. Sign in to the same Apple ID (with iCloud '
      'Keychain turned on), Google account, or password manager on this '
      'device.';
  @override
  String get signInHelpOtherDevice =>
      'You can also use the passkey from another device: the system window '
      'will show a QR code.';
  @override
  String get signInHelpLost =>
      'If the passkey is lost, the account cannot be restored. You can create '
      'a new one.';
  @override
  String get createAccount => 'Create account';
  @override
  String get sessionEnded => 'Your session has ended. Please sign in again.';

  @override
  String get signupTitle => 'Sign up';
  @override
  String get emailTitle => 'Your email';
  @override
  String get emailInUseTitle => 'This email already has an account';
  @override
  String get emailInUseBody =>
      'You can sign in to it only with its passkey. Create a new account '
      'instead? Contacts, groups and chats of the old account will not move '
      'over. The old account stays with whoever has its passkey, but without '
      'this email.';
  @override
  String get emailInUseCreateNew => 'Create new account';
  @override
  String get emailExplainer =>
      'We will send a 6-digit code to it. The account cannot be recovered by '
      'email: you sign in only with a passkey on your phone.';
  @override
  String get emailLabel => 'Email';
  @override
  String get getCode => 'Get code';
  @override
  String get codeTitle => 'Code from the email';
  @override
  String codeSentTo(String email) =>
      'Sent to $email. The code is valid for 10 minutes.';
  @override
  String get continueLabel => 'Continue';
  @override
  String resendIn(int seconds) => 'Resend in $seconds s';
  @override
  String get resendCode => 'Resend code';
  @override
  String get nameTitle => 'Your name';
  @override
  String get nameExplainer =>
      'Your contacts will see this name. You can change it later.';
  @override
  String get nameLabel => 'Name';
  @override
  String get passkeyExplainer =>
      'Next, your phone will offer to create a passkey. It is kept in your '
      'password manager and replaces a password.';
  @override
  String get createPasskey => 'Create passkey';

  @override
  String get deviceSetupProgress => 'Creating encryption keys on this phone…';
  @override
  String get deviceSetupFailed => 'Could not set up this phone';
  @override
  String get conflictTitle => 'This account is open on another phone';
  @override
  String get conflictIntro =>
      'TwoTins works on one phone at a time. If you move the account here:';
  @override
  String get conflictOldPhoneSignedOut =>
      'the old phone will be signed out;';
  @override
  String get conflictHistoryStays =>
      'your chat history stays on the old phone and is not moved here;';
  @override
  String get conflictUndeliveredLost =>
      'messages the old phone has not received yet will be lost;';
  @override
  String get conflictKeyChanged =>
      'your contacts will see that your encryption key changed.';
  @override
  String get conflictConfirm => 'Move account to this phone';
  @override
  String get conflictCancel => 'Don’t move';

  @override
  String get chatsTitle => 'Chats';
  @override
  String get homePlaceholder =>
      'This phone is set up. Your chats will appear here.';
  @override
  String get signOutQuestion => 'Sign out?';
  @override
  String get signOutExplainer =>
      'Your chats and encryption keys stay on this phone. '
      'To come back, sign in with your passkey.';

  @override
  String get chatsEmpty =>
      'No chats yet. Add a contact with an invite to start talking.';
  @override
  String get addContact => 'Add contact';
  @override
  String get noMessagesYet => 'No messages yet. Say hello!';
  @override
  String get messageHint => 'Message';
  @override
  String get send => 'Send';
  @override
  String get undecryptable => 'This message could not be decrypted.';
  @override
  String get unsupportedMessage =>
      'This message is not supported by your version of the app.';
  @override
  String get statusPending => 'Sending';
  @override
  String get statusSent => 'Sent';
  @override
  String get statusRead => 'Read';
  @override
  String get statusFailed => 'Not sent';
  @override
  String get statusBlocked => 'Waiting for your confirmation';
  @override
  String get statusNoPqKeys =>
      'Not sent: this contact’s app does not support post-quantum encryption yet. '
      'It will be retried with your next message.';
  @override
  String get statusUnreachable =>
      'Not sent: this contact’s phone could not be reached. '
      'It will be retried automatically.';
  @override
  String get sendAgain => 'Send again';
  @override
  String deviceConflictBanner(String name) =>
      'The server reports a device for $name that this phone has recorded as '
      'another person’s. Messages to $name are paused. Trust it only after '
      'checking with $name in person.';
  @override
  String get trustDevice => 'Trust device';
  @override
  String deviceUnverifiedBanner(String name) =>
      'The server reports one more device for $name, and you have not '
      'verified any of $name’s keys yet. Messages to $name are paused. '
      'Compare safety numbers before you trust it.';
  @override
  String deviceSameKeyBanner(String name) =>
      'Messages from $name came from another device under the key you '
      'trust. Messages to $name are paused. Trust this device only if $name '
      'confirmed to you that they added it.';
  @override
  String verifiedKeyChangedBanner(String name) =>
      'The key you verified for $name has changed. This happens with a new '
      'phone, but also if someone swapped the key. Messages to $name are '
      'paused. Compare safety numbers with $name again before you confirm.';
  @override
  String keyRejectedBanner(String name) =>
      'You rejected $name’s new key: messages are not sent until the key '
      'matches the verified one again or you verify the new one.';
  @override
  String get dontTrust => 'Don’t trust';
  @override
  String get dontTrustTitle => 'Don’t trust the new key?';
  @override
  String dontTrustBody(String name) =>
      'You keep trusting $name’s previous key. Messages that came under the '
      'new key stay unreadable, and nothing is sent to $name until the server '
      'reports the previous key again or you verify the new one.';
  @override
  String deferredNotice(int n) => n == 1
      ? '1 message under a new key. Compare and confirm the key to read it.'
      : '$n messages under a new key. Compare and confirm the key to read them.';
  @override
  String get contactInfo => 'Contact';
  @override
  String get verified => 'Verified';
  @override
  String get notVerified => 'Not verified';
  @override
  String get safetyNumber => 'Safety number';
  @override
  String safetyNumberExplainer(String name) =>
      'Compare these numbers with $name in person or by a call you trust, or '
      'scan the code on $name’s screen. They match on both phones only if '
      'nobody has swapped your keys. The number changes when $name moves to '
      'a new phone.';
  @override
  String get safetyNumberPending =>
      'This is the code of the new key that waits for your decision, not of '
      'the key you trusted so far.';
  @override
  String get safetyNumberRejected => 'This is the code of the key you rejected.';
  @override
  String get scanTheirCode => 'Scan contact’s code';
  @override
  String get markVerified => 'Mark as verified';
  @override
  String get markVerifiedTitle => 'Mark as verified?';
  @override
  String markVerifiedBody(String name) =>
      'Do this only if you compared all 60 digits with $name in person or by a '
      'call you trust, and they are the same.';
  @override
  String get safetyNumberMatch => 'The codes match. The key is verified.';
  @override
  String get safetyNumberMismatch =>
      'The codes do not match. Someone may have swapped the key, or this is '
      'another person’s or an old code. Nothing was changed.';
  @override
  String get safetyNumberBadCode =>
      'This is not a safety number code of this app version. Nothing was changed.';
  @override
  String get safetyNumberChanged =>
      'The contact’s key changed while this screen was open. Nothing was '
      'confirmed: check the new code.';
  @override
  String get noSafetyNumber => 'No key is known for this contact yet.';
  @override
  String get checkSafetyNumber => 'Compare codes';
  @override
  String get keyChangedAgain =>
      'The security key or device changed again. Check it and confirm again.';
  @override
  String get trustDeviceTitle => 'Trust this device?';
  @override
  String trustDeviceBody(String name) =>
      'This phone has recorded the device as belonging to someone else. If you '
      'trust it, it is moved to $name and messages from it are shown as '
      '$name’s. Do this only if $name confirmed the new device to you.';
  @override
  String trustNewDeviceBody(String name) =>
      'If you trust this device, messages to $name go to it and messages '
      'from it are shown as $name’s. Do this only if $name confirmed the new '
      'device to you.';
  @override
  String get deviceKeyMismatchNotice =>
      'A message came from a device of this contact with an unexpected '
      'security key and could not be shown.';
  @override
  String keyChangedBanner(String name) =>
      '$name’s security key changed, probably because of a new phone. '
      'Messages to $name are paused until you confirm.';
  @override
  String get confirmNewKey => 'Confirm new key';
  @override
  String get you => 'You';

  @override
  String get aboutTitle =>
      'About';
  @override
  String aboutVersion(String version) =>
      'Version $version';
  @override
  String get aboutLicenseNotice =>
      'This is free software: you may use, study, change and share it under the GNU Affero '
      'General Public License, version 3. It comes with no warranty.';
  @override
  String get aboutSourceCode =>
      'Source code of this version';
  @override
  String get aboutSourceRepository =>
      'Source code';
  @override
  String get aboutLinkCopied =>
      'Link copied';
  @override
  String get aboutLicense =>
      'License';
  @override
  String get aboutThirdParty =>
      'Third-party licenses';
  @override
  String get privacyPolicy => 'Privacy policy';
  @override
  String get support => 'Support';
  @override
  String get webLocalePrefix => '';
  @override
  String get settingsTitle => 'Settings';
  @override
  String get readReceiptsTitle => 'Read receipts';
  @override
  String get readReceiptsExplainer =>
      'If turned off, you won’t send or see read receipts.';
  @override
  String get notificationsDisabledTitle => 'Notifications are off';
  @override
  String get notificationsDisabledExplainer =>
      'Turn on notifications in system settings to be alerted about new messages.';

  @override
  String get yourInvite => 'Your invite';
  @override
  String get inviteExplainer =>
      'Show this QR code or send the link. It works once, for 24 hours. '
      'Your email is not shown to the other person.';
  @override
  String get createInvite => 'Create invite';
  @override
  String get shareInvite => 'Share';
  @override
  String shareInviteText(String code) =>
      'Add me in TwoTins. Open the app, tap “Add contact” and paste: $code';
  @override
  String get haveInvite => 'Got an invite?';
  @override
  String get scanQr => 'Scan QR code';
  @override
  String get pasteInvite => 'Invite code or message';
  @override
  String get add => 'Add';
  @override
  String get errInviteInvalid => 'This does not look like an invite.';
  @override
  String get errInviteNotFound => 'Invite not found. Ask for a new one.';
  @override
  String get errInviteUsed => 'This invite was already used. Ask for a new one.';
  @override
  String get errInviteExpired => 'This invite has expired. Ask for a new one.';
  @override
  String get errInviteSelf => 'This is your own invite.';
  @override
  String get errCamera =>
      'No access to the camera. Allow it in settings or paste the code.';

  @override
  String get errPasskeyNoCredentials =>
      'There is no TwoTins passkey on this phone.';
  @override
  String get errPasskeyDomain =>
      'The app is not linked to the server domain. This is a configuration '
      'error, please tell the pilot administrator.';
  @override
  String get errPasskeyUnsupported =>
      'This phone does not support passkeys. Android 9+ or iOS 16+ with a '
      'screen lock is required.';
  @override
  String get errPasskeyNoProvider =>
      'There is nowhere to save the passkey. Sign in to a Google account '
      'or turn on a password manager.';
  @override
  String get errTimeout => 'Timed out. Please try again.';
  @override
  String get errPasskeyOther => 'Passkey check failed.';
  @override
  String get errNetwork =>
      'Cannot reach the server. Check your connection and try again.';
  @override
  String get errCheckInput => 'Please check what you entered.';
  @override
  String errRateLimited(Duration? retryAfter) {
    if (retryAfter == null) return 'Too many attempts. Please wait a bit.';
    final m = (retryAfter.inSeconds / 60).ceil();
    return m <= 1
        ? 'Too many attempts. Try again in a minute.'
        : 'Too many attempts. Try again in $m minutes.';
  }

  @override
  String get errEmailUnavailable =>
      'Could not send the email. Please try later.';
  @override
  String errCodeInvalid(int? attemptsLeft) => attemptsLeft == null
      ? 'Wrong code.'
      : 'Wrong code. Attempts left: $attemptsLeft.';
  @override
  String get errCodeExpired => 'The code has expired. Request a new one.';
  @override
  String get errCodeAttemptsExceeded =>
      'Too many wrong codes. Request a new one.';
  @override
  String get errCodeNoLongerValid =>
      'This code is no longer valid. Request a new one.';
  @override
  String get errAccountExists =>
      'This email was just used for another new account. Confirm the email '
      'again.';
  @override
  String get errRegistrationExpired =>
      'Email confirmation has expired. Please start again.';
  @override
  String get errCeremonyInvalid => 'The check has expired. Please try again.';
  @override
  String get errPasskeyInvalid => 'The server did not accept the passkey.';
  @override
  String errServer(String code) => 'Server error ($code). Please try again.';
  @override
  String get errUnsupportedDbVersion =>
      'Your chats were saved by a newer version of TwoTins. Update the app to '
      'open them — your messages are safe.';
  @override
  String get errDbMigrationFailed =>
      'Could not update the local database. Restart the app; if that does not '
      'help, contact support. Do not uninstall the app, or your chat history '
      'will be lost.';
  @override
  String get errUnknown => 'Something went wrong. Please try again.';

  @override
  String get updateRequiredTitle => 'Update the app';
  @override
  String get updateRequiredBody =>
      'This version of the app is no longer supported. '
      'Install the latest version to keep chatting.';

  @override
  String get newGroup => 'New group';
  @override
  String get groupInvitesTitle => 'Group invites';
  @override
  String get noGroupInvites => 'No pending group invites.';
  @override
  String get groupNameLabel => 'Group name';
  @override
  String get groupNameDefault => 'Group';
  @override
  String get createGroupAction => 'Create group';
  @override
  String get selectContactsToInvite => 'Invite contacts';
  @override
  String get accept => 'Accept';
  @override
  String get decline => 'Decline';
  @override
  String invitedBy(String name) => 'Invited by $name';
  @override
  String get groupInfoTitle => 'Group info';
  @override
  String get groupMembersTitle => 'Members';
  @override
  String get roleOwner => 'Owner';
  @override
  String get roleMember => 'Member';
  @override
  String get inviteMembers => 'Invite contacts';
  @override
  String get noContactsToInvite => 'No contacts left to invite.';
  @override
  String get renameGroup => 'Rename group';
  @override
  String get save => 'Save';
  @override
  String get removeMember => 'Remove from group';
  @override
  String get transferOwnership => 'Make owner';
  @override
  String get leaveGroup => 'Leave group';
  @override
  String get closeGroup => 'Close group';
  @override
  String confirmRemoveMember(String name) => 'Remove $name from the group?';
  @override
  String confirmTransferOwnership(String name) =>
      'Transfer group ownership to $name?';
  @override
  String get confirmLeaveGroup => 'Leave this group?';
  @override
  String get confirmCloseGroup =>
      'Close this group? No one will be able to send messages to it.';
  @override
  String get groupJoinedNotice => 'You joined the group';
  @override
  String groupRenamedNotice(String name) => 'Group renamed to “$name”';
  @override
  String get groupClosedNotice => 'This group is closed.';
  @override
  String get groupNotMemberNotice => 'You are no longer a member of this group.';
  @override
  String get unknownMember => 'Member';
  @override
  String get memberDeviceProblem =>
      'Device could not be verified: this member does not receive your '
      'messages in this group';
  @override
  String undeliveredTo(int count) => count == 1
      ? 'Not delivered to 1 member'
      : 'Not delivered to $count members';

  @override
  String get errStaleGroupVersion =>
      'Group membership changed. Refreshing — please try again.';
  @override
  String get errAlreadyMember => 'This user is already a member of the group.';
  @override
  String get errGroupFull => 'The group has reached its member limit.';
  @override
  String get errGroupClosed => 'This group is closed.';
  @override
  String get errInviteAlreadyResponded =>
      'This invite has already been answered or cancelled.';
  @override
  String get errOwnerMustTransfer =>
      'Transfer ownership to another member before leaving.';
  @override
  String get errGroupNotEmpty =>
      'Only an empty group can be closed. Remove other members first.';
  @override
  String get errTargetNotMember => 'This user is no longer in the group.';
  @override
  String get errGroupForbidden => 'You do not have permission for this action.';
  @override
  String get errGroupNotFound => 'Group not found.';
  @override
  String get errGroupInviteNotFound => 'Group invite not found.';

  @override
  String get attachFile => 'Attach';
  @override
  String get attachPhoto => 'Photo from gallery';
  @override
  String get attachVideo => 'Video from gallery';
  @override
  String get attachDocument => 'File';
  @override
  String get statusUploading => 'Uploading…';
  @override
  String get attachmentPhotoLabel => 'Photo';
  @override
  String get attachmentVideoLabel => 'Video';
  @override
  String get attachmentFileLabel => 'File';
  @override
  String get downloadAttachment => 'Download';
  @override
  String get downloadingAttachment => 'Downloading…';
  @override
  String get uploadingAttachment => 'Uploading…';

  @override
  String get waitingForNetwork => 'Waiting for network…';
  @override
  String get attachmentExpired => 'Attachment is no longer available';
  @override
  String get attachmentCorrupted => 'File is corrupted';
  @override
  String get attachmentOpenIn => 'Open in…';
  @override
  String get attachmentShareExport => 'Save / Share';
  @override
  String get attachmentOpenFailed => 'Could not open this file';
  @override
  String get attachmentRetry => 'Retry';
  @override
  String get deleteMessage => 'Delete';
  @override
  String get errAttachmentTooLarge =>
      'File is too large. Maximum encrypted size is 100 MiB.';
  @override
  String get errQuotaExceeded => 'Attachment storage quota exceeded.';
  @override
  String get errDiskFull => 'Not enough storage space on the device.';
  @override
  String get errAttachmentNotReady =>
      'Attachment upload was not ready. Please try again.';
  @override
  String get unstrippedMetadataTitle => 'Metadata cannot be removed';
  @override
  String unstrippedMetadataBody(String name) =>
      'This image format ($name) may keep GPS location and camera metadata. '
      'Send anyway?';
  @override
  String get sendAnyway => 'Send anyway';

  @override
  String get deleteAccountTitle => 'Delete account';
  @override
  String get deleteAccountAction => 'Delete account';
  @override
  String get deleteAccountIntro => 'If you delete your account:';
  @override
  String get deleteAccountPermanent =>
      'Your account, contacts, and chat history on this phone will be deleted '
      'permanently and cannot be recovered.';
  @override
  String get deleteAccountPeersKeepHistory =>
      'Messages already received by your contacts will remain on their devices.';
  @override
  String get deleteAccountGroupsTransfer =>
      'Groups you own will transfer to another member, or close if no one else '
      'is in them.';
  @override
  String get deleteAccountEmailFreed =>
      'Your email address will be free to use for a new account.';
  @override
  String get deleteAccountPasskeyManual =>
      'Your passkey will remain in your password manager — you can delete it '
      'manually.';
  @override
  String get deleteAccountConfirmTitle => 'Delete account permanently?';
  @override
  String get deleteAccountConfirmBody =>
      'This cannot be undone. You will be asked to confirm with your passkey.';
  @override
  String get deleteAccountConfirmAction => 'Delete';
  @override
  String get deleteAccountProgress => 'Deleting account…';
  @override
  String get accountDeletedTitle => 'Account deleted';
  @override
  String get accountDeletedPasskeyHint =>
      'Your passkey remains in your password manager — you can delete it '
      'manually.';
  @override
  String get accountDeletedLabel => 'Account deleted';
  @override
  String get errWrongAccountPasskey =>
      'You selected a passkey for a different account. Nothing was deleted.';
  @override
  String get errFreshAuthRequired =>
      'Passkey confirmation expired. Please try again.';
  @override
  String get errDeleteUnconfirmed =>
      'Could not confirm account deletion. Please try again.';

  @override
  String get blockUser => 'Block';
  @override
  String get unblockUser => 'Unblock';
  @override
  String get blockedUsersTitle => 'Blocked users';
  @override
  String get noBlockedUsers => 'No blocked users.';
  @override
  String get blockedLabel => 'Blocked';
  @override
  String get youBlockedThisPerson => 'You blocked this person';
  @override
  String blockConfirmTitle(String name) => 'Block $name?';
  @override
  String blockConfirmBody(String name) =>
      'You will stop receiving notifications and messages from $name in '
      'direct chats and shared groups, and their group invites will be '
      'hidden.\n\n'
      'Messages sent while they are blocked will not appear even if you '
      'unblock them later.\n\n'
      '$name will not be notified. They will remain in shared groups and '
      'will still receive your messages there.';
  @override
  String get errUserBlocked => 'This user is blocked.';

  @override
  String get report => 'Report';
  @override
  String get reportUserTitle => 'Report user';
  @override
  String get reportGroupTitle => 'Report group';
  @override
  String get reportMessageTitle => 'Report message';
  @override
  String get reportReasonTitle => 'Reason';
  @override
  String get reportReasonSpam => 'Spam';
  @override
  String get reportReasonHarassment => 'Harassment or abuse';
  @override
  String get reportReasonViolence => 'Violence or threats';
  @override
  String get reportReasonSexualContent => 'Sexual content';
  @override
  String get reportReasonChildSafety => 'Child safety';
  @override
  String get reportReasonOtherIllegal => 'Other illegal content';
  @override
  String get reportReasonOther => 'Other';
  @override
  String get reportCommentLabel => 'Comment (optional)';
  @override
  String get reportCommentHint => 'Describe what happened';
  @override
  String get reportMessagesTitle => 'Messages to include (optional)';
  @override
  String reportMessagesSelectedCount(int count, int max) =>
      '$count of $max selected';
  @override
  String get reportAddMessages => 'Select messages';
  @override
  String get reportNoMessagesAvailable =>
      'No text messages available to attach.';
  @override
  String get reportMessagesLimitReached =>
      'You can attach up to 10 messages.';
  @override
  String get reportDisclosure =>
      'Selected message texts will be sent to the TwoTins operator in '
      'plaintext. The rest of your conversation remains end-to-end '
      'encrypted. Photos and files are not sent. Reports are stored for '
      '90 days. The reported person will not be notified.';
  @override
  String get reportPreviewAction => 'Review report';
  @override
  String get reportPreviewTitle => 'Review report';
  @override
  String get reportPreviewTarget => 'Person';
  @override
  String get reportPreviewGroup => 'Group';
  @override
  String get reportPreviewReason => 'Reason';
  @override
  String get reportPreviewComment => 'Comment';
  @override
  String get reportPreviewMessages => 'Messages';
  @override
  String get reportPreviewNoMessages => 'No messages attached';
  @override
  String get reportMessageTruncated => 'Truncated to 4000 characters';
  @override
  String get reportEditAction => 'Edit';
  @override
  String get reportSubmitAction => 'Send report';
  @override
  String get reportSentTitle => 'Report sent';
  @override
  String get reportSentBody =>
      'Thank you. The TwoTins operator will review your report.';
  @override
  String reportOfferBlock(String name) => 'Block $name as well?';
  @override
  String get done => 'Done';
  @override
  String get errReportRateLimited =>
      'Daily report limit reached. Please try again tomorrow.';
  @override
  String get errNotAContact =>
      'This user is not in your contacts or shared groups.';
  @override
  String get errAccountSuspended =>
      'This account has been suspended for violating the rules. You cannot '
      'sign in or register with this email.';

  @override
  String get devPasskeyBanner => 'DEV passkey — not for real data';
}
