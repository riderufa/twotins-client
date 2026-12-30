import '../api/api_client.dart';
import '../auth/auth_controller.dart'
    show AccountDeletionUnconfirmedException, WrongAccountPasskeyException;
import '../auth/passkeys.dart';
import '../chat/attachments/attachment_service.dart';
import '../chat/domain/message_service.dart' show SendBlocked;
import '../l10n/strings.dart';
import '../storage/app_db.dart' show DbMigrationFailed, UnsupportedDbVersion;

/// Human-readable text for a failure, or `null` when nothing should be shown
/// (the user closed the passkey dialog).
String? errorText(S s, Object e) {
  if (e is PasskeyException) {
    return switch (e.failure) {
      PasskeyFailure.cancelled => null,
      PasskeyFailure.noCredentials => s.errPasskeyNoCredentials,
      PasskeyFailure.domainNotAssociated => s.errPasskeyDomain,
      PasskeyFailure.unsupported => s.errPasskeyUnsupported,
      PasskeyFailure.noProvider => s.errPasskeyNoProvider,
      PasskeyFailure.timeout => s.errTimeout,
      PasskeyFailure.other => s.errPasskeyOther,
    };
  }
  if (e is WrongAccountPasskeyException) return s.errWrongAccountPasskey;
  if (e is AccountDeletionUnconfirmedException) return s.errDeleteUnconfirmed;
  if (e is UnsupportedDbVersion) return s.errUnsupportedDbVersion;
  if (e is DbMigrationFailed) return s.errDbMigrationFailed;
  if (e is AttachmentCancelledException) return null;
  if (e is AttachmentTooLargeException) return s.errAttachmentTooLarge;
  if (e is AttachmentDiskSpaceException) return s.errDiskFull;
  if (e is AttachmentIoException) return s.attachmentOpenFailed;
  if (e is AttachmentCorruptedException) return s.attachmentCorrupted;
  if (e is NetworkException) return s.errNetwork;
  if (e is SendBlocked) {
    return switch (e.reason) {
      'group_forbidden' => s.errGroupForbidden,
      'group_not_found' => s.errGroupNotFound,
      'group_not_member' => s.groupNotMemberNotice,
      'key_changed' => s.statusBlocked,
      'no_pq_keys' => s.statusNoPqKeys,
      'account_deleted' => s.accountDeletedLabel,
      'user_blocked' => s.errUserBlocked,
      _ => s.errUnknown,
    };
  }
  if (e is ApiException) {
    return switch (e.code) {
      'validation_failed' || 'bad_request' => s.errCheckInput,
      'rate_limited' => s.errRateLimited(e.retryAfter),
      'email_unavailable' => s.errEmailUnavailable,
      'code_invalid' => s.errCodeInvalid(e.details['attempts_left'] as int?),
      'code_expired' => s.errCodeExpired,
      'code_attempts_exceeded' => s.errCodeAttemptsExceeded,
      'attempt_not_found' || 'attempt_already_used' => s.errCodeNoLongerValid,
      'account_exists' => s.errAccountExists,
      'registration_token_invalid' => s.errRegistrationExpired,
      'ceremony_invalid' => s.errCeremonyInvalid,
      'passkey_invalid' => s.errPasskeyInvalid,
      'invite_not_found' => s.errInviteNotFound,
      'invite_used' => s.errInviteUsed,
      'invite_expired' => s.errInviteExpired,
      'invite_self' => s.errInviteSelf,
      'stale_group_version' => s.errStaleGroupVersion,
      'already_member' => s.errAlreadyMember,
      'group_full' => s.errGroupFull,
      'group_closed' => s.errGroupClosed,
      'invite_already_responded' => s.errInviteAlreadyResponded,
      'owner_must_transfer' => s.errOwnerMustTransfer,
      'group_not_empty' => s.errGroupNotEmpty,
      'target_not_member' => s.errTargetNotMember,
      'group_forbidden' => s.errGroupForbidden,
      'group_not_found' => s.errGroupNotFound,
      'group_invite_not_found' => s.errGroupInviteNotFound,
      'attachment_too_large' => s.errAttachmentTooLarge,
      'quota_exceeded' => s.errQuotaExceeded,
      'attachment_expired' || 'attachment_not_found' => s.attachmentExpired,
      'attachment_not_ready' => s.errAttachmentNotReady,
      'fresh_auth_required' => s.errFreshAuthRequired,
      'account_suspended' => s.errAccountSuspended,
      'not_a_contact' => s.errNotAContact,
      'client_update_required' => s.updateRequiredBody,
      'session_revoked' ||
      'refresh_reused' ||
      'refresh_invalid' ||
      'unauthorized' =>
        s.sessionEnded,
      _ => s.errServer(e.code),
    };
  }
  return s.errUnknown;
}
