import 'package:material_ui/material_ui.dart';

import 'strings_en.dart';
import 'strings_ru.dart';

/// UI strings. English is the primary language and the fallback for every
/// locale other than Russian.
///
/// Hand-written instead of gen-l10n: each language implements this class,
/// so a missing translation is a compile error.
abstract class S {
  const S();

  static S of(BuildContext context) =>
      Localizations.of<S>(context, S) ?? const StringsEn();

  static const supportedLocales = [Locale('en'), Locale('ru')];

  static const LocalizationsDelegate<S> delegate = _Delegate();

  static List<LocalizationsDelegate<dynamic>> get delegates => [
        delegate,
        ...GlobalMaterialLocalizations.delegates,
      ];

  /// Picks the language for a device locale list: Russian if the user prefers
  /// it over English, otherwise English.
  static Locale resolve(List<Locale>? preferred, Iterable<Locale> supported) {
    for (final l in preferred ?? const <Locale>[]) {
      if (l.languageCode == 'ru') return const Locale('ru');
      if (l.languageCode == 'en') return const Locale('en');
    }
    return const Locale('en');
  }

  // ---- app
  String get appName;
  String get tagline;
  String get retry;
  String get cancel;
  String get signOut;
  String get startupStorageErrorTitle;
  String get startupStorageErrorBody;
  String get startupResetDataAction;
  String get startupResetDataTitle;
  String get startupResetDataBody;
  String get startupResetDataConfirm;

  // ---- welcome
  String get signInWithPasskey;
  String get signInTryAgain;
  String get signInHelpTitle;
  String get signInHelpWhereApple;
  String get signInHelpWhereGoogle;
  String get signInHelpWhereOther;
  String get signInHelpOtherDevice;
  String get signInHelpLost;
  String get createAccount;
  String get sessionEnded;

  // ---- signup
  String get signupTitle;
  String get emailTitle;
  String get emailInUseTitle;
  String get emailInUseBody;
  String get emailInUseCreateNew;
  String get emailExplainer;
  String get emailLabel;
  String get getCode;
  String get codeTitle;
  String codeSentTo(String email);
  String get continueLabel;
  String resendIn(int seconds);
  String get resendCode;
  String get nameTitle;
  String get nameExplainer;
  String get nameLabel;
  String get passkeyExplainer;
  String get createPasskey;

  // ---- device
  String get deviceSetupProgress;
  String get deviceSetupFailed;
  String get conflictTitle;
  String get conflictIntro;
  String get conflictOldPhoneSignedOut;
  String get conflictHistoryStays;
  String get conflictUndeliveredLost;
  String get conflictKeyChanged;
  String get conflictConfirm;
  String get conflictCancel;

  // ---- home
  String get chatsTitle;
  String get homePlaceholder;
  String get signOutQuestion;
  String get signOutExplainer;


  // ---- chats
  String get chatsEmpty;
  String get addContact;
  String get noMessagesYet;
  String get messageHint;
  String get send;
  String get undecryptable;
  String get unsupportedMessage;
  String get statusPending;
  String get statusSent;
  String get statusRead;
  String get statusFailed;
  String get statusBlocked;
  String get statusNoPqKeys;
  String get statusUnreachable;
  String get sendAgain;
  String keyChangedBanner(String name);
  String get confirmNewKey;
  String deviceConflictBanner(String name);
  String get trustDevice;
  String get keyChangedAgain;
  String deviceUnverifiedBanner(String name);
  String deviceSameKeyBanner(String name);
  String verifiedKeyChangedBanner(String name);
  String keyRejectedBanner(String name);
  String get dontTrust;
  String get dontTrustTitle;
  String dontTrustBody(String name);
  String deferredNotice(int n);
  String get contactInfo;
  String get verified;
  String get notVerified;
  String get safetyNumber;
  String safetyNumberExplainer(String name);
  String get safetyNumberPending;
  String get safetyNumberRejected;
  String get scanTheirCode;
  String get markVerified;
  String get markVerifiedTitle;
  String markVerifiedBody(String name);
  String get safetyNumberMatch;
  String get safetyNumberMismatch;
  String get safetyNumberBadCode;
  String get safetyNumberChanged;
  String get noSafetyNumber;
  String get checkSafetyNumber;
  String get trustDeviceTitle;
  String trustDeviceBody(String name);
  String trustNewDeviceBody(String name);
  String get deviceKeyMismatchNotice;
  String get you;

  // ---- about
  String get aboutTitle;
  String aboutVersion(String version);
  String get aboutLicenseNotice;
  String get aboutSourceCode;
  String get aboutSourceRepository;
  String get aboutLinkCopied;
  String get aboutLicense;
  String get aboutThirdParty;
  String get privacyPolicy;
  String get support;
  String get webLocalePrefix;

  // ---- settings
  String get settingsTitle;
  String get readReceiptsTitle;
  String get readReceiptsExplainer;
  String get notificationsDisabledTitle;
  String get notificationsDisabledExplainer;

  // ---- invites
  String get yourInvite;
  String get inviteExplainer;
  String get createInvite;
  String get shareInvite;
  String shareInviteText(String code);
  String get haveInvite;
  String get scanQr;
  String get pasteInvite;
  String get add;
  String get errInviteInvalid;
  String get errInviteNotFound;
  String get errInviteUsed;
  String get errInviteExpired;
  String get errInviteSelf;
  String get errCamera;
  // ---- errors
  String get errPasskeyNoCredentials;
  String get errPasskeyDomain;
  String get errPasskeyUnsupported;
  String get errPasskeyNoProvider;
  String get errTimeout;
  String get errPasskeyOther;
  String get errNetwork;
  String get errCheckInput;
  String errRateLimited(Duration? retryAfter);
  String get errEmailUnavailable;
  String errCodeInvalid(int? attemptsLeft);
  String get errCodeExpired;
  String get errCodeAttemptsExceeded;
  String get errCodeNoLongerValid;
  String get errAccountExists;
  String get errRegistrationExpired;
  String get errCeremonyInvalid;
  String get errPasskeyInvalid;
  String errServer(String code);
  String get errUnsupportedDbVersion;
  String get errDbMigrationFailed;
  String get errUnknown;

  // ---- app version no longer supported (426 client_update_required)
  String get updateRequiredTitle;
  String get updateRequiredBody;

  // ---- groups
  String get newGroup;
  String get groupInvitesTitle;
  String get noGroupInvites;
  String get groupNameLabel;
  String get groupNameDefault;
  String get createGroupAction;
  String get selectContactsToInvite;
  String get accept;
  String get decline;
  String invitedBy(String name);
  String get groupInfoTitle;
  String get groupMembersTitle;
  String get roleOwner;
  String get roleMember;
  String get inviteMembers;
  String get noContactsToInvite;
  String get renameGroup;
  String get save;
  String get removeMember;
  String get transferOwnership;
  String get leaveGroup;
  String get closeGroup;
  String confirmRemoveMember(String name);
  String confirmTransferOwnership(String name);
  String get confirmLeaveGroup;
  String get confirmCloseGroup;
  String get groupJoinedNotice;
  String groupRenamedNotice(String name);
  String get groupClosedNotice;
  String get groupNotMemberNotice;
  String get unknownMember;
  String get memberDeviceProblem;
  String undeliveredTo(int count);

  // ---- group errors
  String get errStaleGroupVersion;
  String get errAlreadyMember;
  String get errGroupFull;
  String get errGroupClosed;
  String get errInviteAlreadyResponded;
  String get errOwnerMustTransfer;
  String get errGroupNotEmpty;
  String get errTargetNotMember;
  String get errGroupForbidden;
  String get errGroupNotFound;
  String get errGroupInviteNotFound;

  // ---- attachments
  String get attachFile;
  String get attachPhoto;
  String get attachVideo;
  String get attachDocument;
  String get statusUploading;
  String get attachmentPhotoLabel;
  String get attachmentVideoLabel;
  String get attachmentFileLabel;
  String get downloadAttachment;
  String get downloadingAttachment;
  String get uploadingAttachment;
  String get waitingForNetwork;
  String get attachmentExpired;
  String get attachmentCorrupted;
  String get attachmentOpenIn;
  String get attachmentShareExport;
  String get attachmentOpenFailed;
  String get attachmentRetry;
  String get deleteMessage;
  String get errAttachmentTooLarge;
  String get errQuotaExceeded;
  String get errDiskFull;
  String get errAttachmentNotReady;
  String get unstrippedMetadataTitle;
  String unstrippedMetadataBody(String name);
  String get sendAnyway;

  // ---- account deletion
  String get deleteAccountTitle;
  String get deleteAccountAction;
  String get deleteAccountIntro;
  String get deleteAccountPermanent;
  String get deleteAccountPeersKeepHistory;
  String get deleteAccountGroupsTransfer;
  String get deleteAccountEmailFreed;
  String get deleteAccountPasskeyManual;
  String get deleteAccountConfirmTitle;
  String get deleteAccountConfirmBody;
  String get deleteAccountConfirmAction;
  String get deleteAccountProgress;
  String get accountDeletedTitle;
  String get accountDeletedPasskeyHint;
  String get accountDeletedLabel;
  String get errWrongAccountPasskey;
  String get errFreshAuthRequired;
  String get errDeleteUnconfirmed;

  // ---- blocking, reporting & suspended account
  String get blockUser;
  String get unblockUser;
  String get blockedUsersTitle;
  String get noBlockedUsers;
  String get blockedLabel;
  String get youBlockedThisPerson;
  String blockConfirmTitle(String name);
  String blockConfirmBody(String name);
  String get errUserBlocked;

  String get report;
  String get reportUserTitle;
  String get reportGroupTitle;
  String get reportMessageTitle;
  String get reportReasonTitle;
  String get reportReasonSpam;
  String get reportReasonHarassment;
  String get reportReasonViolence;
  String get reportReasonSexualContent;
  String get reportReasonChildSafety;
  String get reportReasonOtherIllegal;
  String get reportReasonOther;
  String get reportCommentLabel;
  String get reportCommentHint;
  String get reportMessagesTitle;
  String reportMessagesSelectedCount(int count, int max);
  String get reportAddMessages;
  String get reportNoMessagesAvailable;
  String get reportMessagesLimitReached;
  String get reportDisclosure;
  String get reportPreviewAction;
  String get reportPreviewTitle;
  String get reportPreviewTarget;
  String get reportPreviewGroup;
  String get reportPreviewReason;
  String get reportPreviewComment;
  String get reportPreviewMessages;
  String get reportPreviewNoMessages;
  String get reportMessageTruncated;
  String get reportEditAction;
  String get reportSubmitAction;
  String get reportSentTitle;
  String get reportSentBody;
  String reportOfferBlock(String name);
  String get done;
  String get errReportRateLimited;
  String get errNotAContact;
  String get errAccountSuspended;

  // ---- dev mode
  String get devPasskeyBanner;
}

class _Delegate extends LocalizationsDelegate<S> {
  const _Delegate();

  @override
  bool isSupported(Locale locale) =>
      S.supportedLocales.any((l) => l.languageCode == locale.languageCode);

  @override
  Future<S> load(Locale locale) async =>
      locale.languageCode == 'ru' ? const StringsRu() : const StringsEn();

  @override
  bool shouldReload(_Delegate old) => false;
}
