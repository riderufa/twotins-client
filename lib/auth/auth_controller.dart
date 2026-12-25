import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../api/api_client.dart';
import '../crypto/device_keys.dart';
import '../providers.dart';
import '../storage/secure_store.dart';
import 'passkeys.dart';

enum AuthStage {
  /// Reading the stored session.
  starting,

  /// No session: welcome screen, sign-in or sign-up.
  signedOut,

  /// Signed in, the session is not bound to a device yet: registering keys.
  deviceSetup,

  /// The account already has another active device (new phone).
  /// The user must confirm the replacement explicitly.
  deviceConflict,

  /// Session bound to this phone's device: chats are available.
  ready,
}

/// Why the user landed on the welcome screen without asking to, or after
/// permanently deleting their account.
enum SignedOutReason { sessionEnded, accountDeleted }

/// Thrown by [AuthController.deleteAccount] or [AuthController.replaceDevice]
/// when the user selected a passkey belonging to a different account during
/// re-authentication.
class WrongAccountPasskeyException implements Exception {
  const WrongAccountPasskeyException();
}

/// Thrown by [AuthController.deleteAccount] when deletion could not be
/// confirmed (e.g. session changed mid-flight) so the UI shows a clear error
/// instead of silently stopping.
class AccountDeletionUnconfirmedException implements Exception {
  const AccountDeletionUnconfirmedException();
}

class AuthState {
  const AuthState(
    this.stage, {
    this.userId,
    this.deviceId,
    this.busy = false,
    this.error,
    this.signedOutReason,
  });

  final AuthStage stage;
  final String? userId;
  final String? deviceId;

  /// A request for the current stage is running (device setup / replacement).
  final bool busy;

  /// The last failure of the current stage, to show with a retry button.
  final Object? error;
  final SignedOutReason? signedOutReason;
}

class EmailAttempt {
  const EmailAttempt(this.attemptId, this.expiresAt);
  final String attemptId;
  final DateTime expiresAt;
}

/// A confirmed email: the token that allows creating a new account.
class EmailVerification {
  const EmailVerification(this.registrationToken, {required this.emailInUse});
  final String registrationToken;

  /// Another account already has this email. Registering creates a new, empty
  /// account and moves the email to it; the old account is not accessible by
  /// email and keeps working only for whoever has its passkey.
  final bool emailInUse;
}

final authProvider =
    NotifierProvider<AuthController, AuthState>(AuthController.new);

/// Sign-up, sign-in, device binding and sign-out.
///
/// Signup steps (email → code → name → passkey) return their results to the
/// screen; once a session exists the controller drives the stage itself.
class AuthController extends Notifier<AuthState> {
  ApiClient get _api => ref.read(apiClientProvider);
  AuthStore get _store => ref.read(authStoreProvider);
  DeviceKeyStore _keysFor(String userId) =>
      ref.read(deviceKeyStoreProvider(userId));
  PasskeyGateway get _passkeys => ref.read(passkeyGatewayProvider);
  DateTime Function() get _now => ref.read(clockProvider);
  static const _uuid = Uuid();
  Future<void>? _signingOut;
  Future<void>? _losingSession;
  (String?, String?)? _losingSessionKey;
  Future<bool>? _deleting;
  Future<_ReconcileOutcome>? _reconciling;
  Timer? _reconcileTimer;
  bool _deletingAccount = false;
  String? _activeSessionId;

  /// Window during which a server `401 refresh_invalid` after a pending
  /// deletion request proves the account was deleted (after 24 hours, server
  /// cleanup deletes revoked sessions too, so the same 401 is ambiguous).
  static const pendingDeletionWindow = Duration(hours: 24);

  /// Retry interval for probing an unconfirmed pending deletion while offline.
  static const pendingDeletionRetryInterval = Duration(seconds: 15);

  /// Whether the periodic pending-deletion retry timer is currently active.
  bool get hasReconcileTimer => _reconcileTimer?.isActive ?? false;

  @override
  AuthState build() {
    ref.onDispose(_cancelReconcileTimer);
    scheduleMicrotask(_start);
    return const AuthState(AuthStage.starting);
  }

  Future<void> _start() async {
    await deleteLegacySharedKeys(ref.read(keyValueStoreProvider));
    final pending = await _store.loadPendingDeletion();
    final tokens = await _store.loadSession();
    _api.restore(tokens);
    _activeSessionId = tokens?.sessionId;

    if (pending != null) {
      if (pending.confirmed) {
        final isCurrent = tokens == null || tokens.userId == pending.userId;
        await ref.read(accountWiperProvider).wipe(
              pending.userId,
              isCurrentAccount: isCurrent,
              expectedMarkerId: pending.id.isEmpty ? null : pending.id,
            );
        if (isCurrent) {
          _api.preserveSessionOn401 = false;
          _cancelReconcileTimer();
          _activeSessionId = null;
          state = const AuthState(
            AuthStage.signedOut,
            signedOutReason: SignedOutReason.accountDeleted,
          );
          return;
        }
      } else if (tokens == null ||
          tokens.userId != pending.userId ||
          (pending.sessionId != null &&
              pending.sessionId!.isNotEmpty &&
              tokens.sessionId != pending.sessionId)) {
        // Cannot verify with the server using the session that requested
        // deletion: outcome is unproven, never wipe.
        await _clearPendingIfSame(pending);
      } else {
        _api.preserveSessionOn401 = true;
        final outcome = await _reconcilePendingDeletion(pending);
        switch (outcome) {
          case _ReconcileOutcome.deleted:
          case _ReconcileOutcome.unproven:
            return;
          case _ReconcileOutcome.alive:
          case _ReconcileOutcome.offline:
          case _ReconcileOutcome.aborted:
            // Alive: marker cleared. Offline: marker kept and retry timer
            // scheduled; continue normal startup so the app does not hang.
            break;
        }
      }
    }

    if (tokens == null) {
      state = const AuthState(AuthStage.signedOut);
      return;
    }
    if (await _isBoundHere(tokens)) {
      // Works offline: the server is asked only when something needs it.
      state = AuthState(AuthStage.ready,
          userId: tokens.userId, deviceId: tokens.deviceId);
    } else {
      await _setupDevice();
    }
  }

  // ---------------------------------------------------------------- signup

  /// Sends a 6-digit code. Same answer for new and existing addresses.
  Future<EmailAttempt> startEmail(String email) async {
    final j = await _api.post('/v1/signup/email/start', {'email': email});
    return EmailAttempt(j['attempt_id'] as String,
        DateTime.parse(j['expires_at'] as String));
  }

  /// Exchanges the code for a registration token (15 minutes). The token never
  /// signs in to an existing account; see [EmailVerification.emailInUse].
  Future<EmailVerification> verifyCode(String attemptId, String code) async {
    final j = await _api.post('/v1/signup/email/verify',
        {'attempt_id': attemptId, 'code': code});
    return EmailVerification(j['registration_token'] as String,
        emailInUse: j['email_in_use'] == true);
  }

  /// Creates the passkey and the account, then registers this phone as its device.
  /// Can be called again with the same token after the user cancels the dialog.
  /// [moveEmail]: the user confirmed taking a used email from its account
  /// (see [EmailVerification.emailInUse]); the server refuses such a token
  /// without it. `account_exists`: another new account took the email after
  /// the code was checked; the email must be confirmed again.
  Future<void> createAccount(String registrationToken, String displayName,
      {bool moveEmail = false}) async {
    final opts = await _api.post('/v1/passkeys/register/options', {
      'registration_token': registrationToken,
      'display_name': displayName,
      if (moveEmail) 'move_email': true,
    });
    final options = (opts['options'] as Map).cast<String, dynamic>();
    final rawHandle = (options['user'] as Map?)?['id'];
    final credential = await _passkeys.create(options);
    final j = await _api.post('/v1/passkeys/register/finish', {
      'ceremony_id': opts['ceremony_id'],
      'credential': credential,
    });
    final tokens = SessionTokens.fromJson(j);
    await _store.savePasskeyHandle(rawHandle, tokens.userId);
    await _onSession(tokens);
  }

  // ---------------------------------------------------------------- sign-in

  Future<void> signIn() async {
    await _onSession(await _passkeyLogin(attachDevice: true));
  }

  Future<SessionTokens> _passkeyLogin({
    required bool attachDevice,
    String? expectedUserId,
  }) async {
    final opts = await _api.post('/v1/passkeys/login/options');
    final credential =
        await _passkeys.get((opts['options'] as Map).cast<String, dynamic>());
    final rawHandle = (credential['response'] as Map?)?['userHandle'];
    DeviceCredentials? device;
    if (attachDevice) {
      final mappedUserId = await _store.findUserIdByPasskeyHandle(rawHandle);
      if (mappedUserId != null &&
          (expectedUserId == null || mappedUserId == expectedUserId)) {
        device = await _store.loadDevice(mappedUserId);
      }
    }
    final j = await _api.post('/v1/passkeys/login/finish', {
      'ceremony_id': opts['ceremony_id'],
      'credential': credential,
      if (device != null) 'device_id': device.deviceId,
      if (device != null) 'device_secret': device.deviceSecret,
    });
    final tokens = SessionTokens.fromJson(j);
    if (expectedUserId == null || tokens.userId == expectedUserId) {
      await _store.savePasskeyHandle(rawHandle, tokens.userId);
    }
    return tokens;
  }

  Future<void> _onSession(SessionTokens tokens) async {
    _api.preserveSessionOn401 = false;
    _cancelReconcileTimer();
    final pending = await _store.loadPendingDeletion();
    if (pending != null && !pending.confirmed) {
      // A fresh passkey login/signup proves the account is alive (or belongs
      // to a different account whose old unconfirmed marker cannot be verified).
      await _clearPendingIfSame(pending);
    }
    await _api.setSession(tokens);
    _activeSessionId = tokens.sessionId;
    if (await _isBoundHere(tokens)) {
      state = AuthState(AuthStage.ready,
          userId: tokens.userId, deviceId: tokens.deviceId);
    } else {
      await _setupDevice();
    }
  }

  Future<bool> _isBoundHere(SessionTokens t) async {
    if (t.deviceId == null) return false;
    final device = await _store.loadDevice(t.userId);
    if (device == null ||
        device.userId != t.userId ||
        device.deviceId != t.deviceId) {
      return false;
    }
    final keyStore = _keysFor(t.userId);
    final active = await keyStore.active();
    final expectedKey = device.identityKey;
    if (expectedKey == null) {
      // Legacy record without identity_key: keep previous behaviour so an
      // app update does not force a device replacement.
      return active != null;
    }
    if (active != null &&
        base64Encode(active.identityPublicKey) == expectedKey) {
      return true;
    }
    final pending = await keyStore.pending();
    if (pending != null &&
        base64Encode(pending.identityPublicKey) == expectedKey) {
      // Crash between saveDevice and activate: finish activation in place.
      await keyStore.activate(pending);
      return true;
    }
    return false;
  }

  bool _isSameSession(String userId, String sessionId) {
    final t = _api.tokens;
    return t != null && t.userId == userId && t.sessionId == sessionId;
  }

  // ---------------------------------------------------------------- device

  /// Registers this phone as the account's device (first device of the account).
  Future<void> retryDeviceSetup() => _setupDevice();

  Future<void> _setupDevice() async {
    final startTokens = _api.tokens;
    if (startTokens == null) {
      await onSessionLost();
      return;
    }
    final userId = startTokens.userId;
    final sessionId = startTokens.sessionId;
    final accountApi = _api.forAccount(userId);
    state = AuthState(AuthStage.deviceSetup, userId: userId, busy: true);
    try {
      // Generated once and reused on every retry: a retry with the same
      // identity key is idempotent on the server.
      final keys = await _keysFor(userId).pendingOrGenerate();
      if (!_isSameSession(userId, sessionId)) return;
      final j = await accountApi.authPost('/v1/devices', keys.toApi());
      if (!_isSameSession(userId, sessionId)) return;
      await _bound(j, keys, userId: userId, sessionId: sessionId);
    } on SessionReplacedException {
      return;
    } on ApiException catch (e) {
      if (e.isSessionTerminal) {
        await onSessionLost(
            expectedUserId: userId, expectedSessionId: sessionId);
        return;
      }
      if (!_isSameSession(userId, sessionId)) return;
      if (e.code == 'device_exists') {
        state = AuthState(AuthStage.deviceConflict, userId: userId);
      } else {
        await _fail(AuthStage.deviceSetup, e,
            userId: userId, sessionId: sessionId);
      }
    } on Object catch (e) {
      if (!_isSameSession(userId, sessionId)) return;
      await _fail(AuthStage.deviceSetup, e,
          userId: userId, sessionId: sessionId);
    }
  }

  /// Replaces the account's active device with this phone. The old phone is
  /// signed out, its undelivered messages are dropped, contacts see a new key.
  /// Needs a passkey ceremony within the last 5 minutes: asks for one if needed.
  Future<void> replaceDevice() async {
    final startTokens = _api.tokens;
    if (startTokens == null) {
      await onSessionLost();
      return;
    }
    final userId = startTokens.userId;
    var sessionId = startTokens.sessionId;
    final accountApi = _api.forAccount(userId);
    state = AuthState(AuthStage.deviceConflict, userId: userId, busy: true);
    try {
      final keys = await _keysFor(userId).pendingOrGenerate();
      if (!_isSameSession(userId, sessionId)) return;
      Map<String, dynamic> j;
      try {
        j = await accountApi.authPost('/v1/devices/replace', keys.toApi());
      } on ApiException catch (e) {
        if (e.code != 'fresh_auth_required') rethrow;
        if (!_isSameSession(userId, sessionId)) return;
        final fresh =
            await _passkeyLogin(attachDevice: false, expectedUserId: userId);
        if (fresh.userId != userId) {
          await _api.logoutToken(fresh.accessToken);
          if (!_isSameSession(userId, sessionId)) return;
          throw const WrongAccountPasskeyException();
        }
        if (!_isSameSession(userId, sessionId)) {
          await _api.logoutToken(fresh.accessToken);
          return;
        }
        await _api.setSession(fresh);
        if (!_isSameSession(userId, fresh.sessionId)) return;
        sessionId = fresh.sessionId;
        _activeSessionId = sessionId;
        j = await accountApi.authPost('/v1/devices/replace', keys.toApi());
      }
      if (!_isSameSession(userId, sessionId)) return;
      await _bound(j, keys, userId: userId, sessionId: sessionId);
    } on SessionReplacedException {
      return;
    } on PasskeyException catch (e) {
      if (!_isSameSession(userId, sessionId)) return;
      if (e.failure == PasskeyFailure.cancelled) {
        state = AuthState(AuthStage.deviceConflict, userId: userId);
      } else {
        await _fail(AuthStage.deviceConflict, e,
            userId: userId, sessionId: sessionId);
      }
    } on ApiException catch (e) {
      if (e.isSessionTerminal) {
        await onSessionLost(
            expectedUserId: userId, expectedSessionId: sessionId);
        return;
      }
      if (!_isSameSession(userId, sessionId)) return;
      await _fail(AuthStage.deviceConflict, e,
          userId: userId, sessionId: sessionId);
    } on Object catch (e) {
      if (!_isSameSession(userId, sessionId)) return;
      await _fail(AuthStage.deviceConflict, e,
          userId: userId, sessionId: sessionId);
    }
  }

  Future<void> _bound(
    Map<String, dynamic> j,
    DeviceKeyMaterial keys, {
    required String userId,
    required String sessionId,
  }) async {
    if (!_isSameSession(userId, sessionId)) return;
    final deviceId = j['device_id'] as String;
    // The secret is returned once: store it before anything else, strictly
    // under the explicit [userId], and always follow with activate(keys) for
    // the same explicit [userId] without bailing on session changes in between.
    await _store.saveDevice(DeviceCredentials(
      userId,
      deviceId,
      j['device_secret'] as String,
      identityKey: base64Encode(keys.identityPublicKey),
    ));
    await _keysFor(userId).activate(keys);
    final tokens = _api.tokens;
    if (tokens == null ||
        tokens.userId != userId ||
        tokens.sessionId != sessionId) {
      return;
    }
    await _api.setSession(tokens.withDevice(deviceId));
    if (!_isSameSession(userId, sessionId)) return;
    _activeSessionId = sessionId;
    state = AuthState(AuthStage.ready, userId: userId, deviceId: deviceId);
  }

  Future<void> _fail(
    AuthStage stage,
    Object e, {
    required String userId,
    required String sessionId,
  }) async {
    if (e is ApiException && e.isSessionTerminal) {
      await onSessionLost(expectedUserId: userId, expectedSessionId: sessionId);
      return;
    }
    if (!_isSameSession(userId, sessionId)) return;
    if (e is ApiException && e.code == 'device_already_bound') {
      // The server holds a different identity for this session's device:
      // the local keys are gone. Start over with a clean device state for
      // this account only.
      await _store.clearDevice(userId);
      if (!_isSameSession(userId, sessionId)) return;
      await _endSession(SignedOutReason.sessionEnded);
      return;
    }
    state = AuthState(stage, userId: userId, error: e);
  }

  // ---------------------------------------------------------------- deletion

  /// Permanently deletes the currently signed-in account after fresh passkey
  /// confirmation. Returns `true` if the account was deleted (or confirmed
  /// deleted after a lost response), `false` if the user cancelled the passkey
  /// prompt or the session ended without proving deletion.
  ///
  /// Throws [WrongAccountPasskeyException] if the user picked a passkey of
  /// another account (leaving the current session untouched and revoking the
  /// accidental session on the server), or [ApiException] / [NetworkException]
  /// / [PasskeyException] if the deletion could not be completed.
  Future<bool> deleteAccount() =>
      _deleting ??= _doDeleteAccount().whenComplete(() => _deleting = null);

  Future<bool> _doDeleteAccount() async {
    // Never start a new deletion while a reconciliation is running (prevents
    // a stale reconciliation from clearing the new marker).
    while (_reconciling != null) {
      await _reconciling;
    }

    final targetUserId = state.userId ?? _api.tokens?.userId;
    if (targetUserId == null) return false;

    // 0. Resolve any existing pending-deletion marker BEFORE prompting for
    // passkey: if the account was already deleted after a lost response, wipe
    // it without looping on passkey_invalid; if offline, surface a clear
    // network error without opening the passkey prompt.
    final existing = await _store.loadPendingDeletion();
    if (existing != null) {
      if (existing.confirmed) {
        final wasCurrent = await _wipeConfirmedPending(existing);
        if (wasCurrent) return true;
      } else if (existing.userId == targetUserId &&
          _matchesPendingSession(_api.tokens, existing)) {
        final outcome = await _reconcilePendingDeletion(existing);
        switch (outcome) {
          case _ReconcileOutcome.deleted:
            return true;
          case _ReconcileOutcome.unproven:
            if (state.stage != AuthStage.signedOut) {
              throw const AccountDeletionUnconfirmedException();
            }
            return false;
          case _ReconcileOutcome.aborted:
            if (state.stage != AuthStage.signedOut) {
              throw const AccountDeletionUnconfirmedException();
            }
            return false;
          case _ReconcileOutcome.offline:
            throw NetworkException('offline');
          case _ReconcileOutcome.alive:
            break;
        }
      } else {
        await _clearPendingIfSame(existing);
      }
    }

    // 1. Always request a fresh passkey ceremony. Device credentials are
    // attached only when the selected passkey's userHandle maps to
    // targetUserId so a failed delete keeps this phone bound to the same
    // device and a wrong-account passkey never binds (or revokes push token
    // on) the other account's device.
    final SessionTokens fresh;
    try {
      fresh =
          await _passkeyLogin(attachDevice: true, expectedUserId: targetUserId);
    } on PasskeyException catch (e) {
      if (e.failure == PasskeyFailure.cancelled) return false;
      rethrow;
    }

    // 2. Verify the passkey belongs to the account shown on screen BEFORE
    // replacing the current session.
    if (fresh.userId != targetUserId) {
      await _api.logoutToken(fresh.accessToken);
      throw const WrongAccountPasskeyException();
    }

    // Wait again in case a reconciliation started while the passkey sheet was
    // open.
    while (_reconciling != null) {
      await _reconciling;
    }

    // 3. Protect against background 401s BEFORE replacing the session so there
    // is no window for onSessionLost() -> _endSession() to null out tokens.
    _deletingAccount = true;
    _api.preserveSessionOn401 = true;

    var keepPreserveOn401 = false;
    PendingDeletion? pending;
    try {
      await _api.setSession(fresh);
      _activeSessionId = fresh.sessionId;
      final active = _api.tokens;
      if (active == null ||
          active.userId != targetUserId ||
          active.sessionId != fresh.sessionId) {
        throw const AccountDeletionUnconfirmedException();
      }

      // 4. Persist the pending-deletion marker BEFORE sending the delete
      // request, bound to this login session's `sessionId` (which survives
      // token rotations of this same session) and a unique marker `id`.
      final requestedAt = _now();
      pending = PendingDeletion(
        targetUserId,
        requestedAt,
        id: _uuid.v4(),
        sessionId: active.sessionId,
      );
      await _store.savePendingDeletion(pending);

      await _api.authPost('/v1/me/delete', {'user_id': targetUserId});
      await _confirmAndWipe(pending);
      return true;
    } on ApiException catch (e) {
      final p = pending;
      if (p == null) rethrow;
      if (!e.fromServer) {
        // Locally synthesized error (e.g. session replaced/cleared): never
        // proves deletion.
        await _clearPendingIfSame(p);
        throw const AccountDeletionUnconfirmedException();
      }
      if (e.status == 401) {
        final outcome = e.code == 'unauthorized'
            ? await _probeRefreshAfterUnauthorized(p)
            : await _handleRefreshAuthError(p, e);
        switch (outcome) {
          case _ReconcileOutcome.deleted:
            return true;
          case _ReconcileOutcome.offline:
            keepPreserveOn401 = true;
            rethrow;
          case _ReconcileOutcome.alive:
            rethrow;
          case _ReconcileOutcome.unproven:
          case _ReconcileOutcome.aborted:
            if (state.stage != AuthStage.signedOut) {
              throw const AccountDeletionUnconfirmedException();
            }
            return false;
        }
      }
      if (e.status >= 400 && e.status < 500) {
        // Definitive rejection (e.g. fresh_auth_required, validation_failed):
        // account is alive.
        await _clearPendingIfSame(p);
        rethrow;
      }
      // 5xx: response may have been lost after commit. Probe immediately.
      final outcome = await _reconcilePendingDeletion(p);
      switch (outcome) {
        case _ReconcileOutcome.deleted:
          return true;
        case _ReconcileOutcome.unproven:
        case _ReconcileOutcome.aborted:
          if (state.stage != AuthStage.signedOut) {
            throw const AccountDeletionUnconfirmedException();
          }
          return false;
        case _ReconcileOutcome.alive:
          rethrow;
        case _ReconcileOutcome.offline:
          keepPreserveOn401 = true;
          rethrow;
      }
    } on SessionReplacedException {
      final p = pending;
      if (p != null) await _clearPendingIfSame(p);
      if (state.stage != AuthStage.signedOut) {
        throw const AccountDeletionUnconfirmedException();
      }
      return false;
    } on NetworkException {
      final p = pending;
      if (p == null) rethrow;
      // Response lost or network dropped: probe immediately.
      final outcome = await _reconcilePendingDeletion(p);
      switch (outcome) {
        case _ReconcileOutcome.deleted:
          return true;
        case _ReconcileOutcome.unproven:
        case _ReconcileOutcome.aborted:
          if (state.stage != AuthStage.signedOut) {
            throw const AccountDeletionUnconfirmedException();
          }
          return false;
        case _ReconcileOutcome.alive:
          rethrow;
        case _ReconcileOutcome.offline:
          keepPreserveOn401 = true;
          rethrow;
      }
    } finally {
      _deletingAccount = false;
      if (!keepPreserveOn401) {
        await _maybeReleasePreserveAndTimer();
      }
    }
  }

  static bool _matchesPendingSession(
      SessionTokens? tokens, PendingDeletion pending) {
    if (tokens == null || tokens.userId != pending.userId) return false;
    final sid = pending.sessionId;
    if (sid != null && sid.isNotEmpty) {
      return tokens.sessionId == sid;
    }
    return true;
  }

  /// Checks any pending deletion marker against the server (on app resume,
  /// periodic retry timer, or background 401).
  Future<void> reconcilePendingDeletion() async {
    if (_deletingAccount || state.stage == AuthStage.starting) return;
    final pending = await _store.loadPendingDeletion();
    if (_deletingAccount || state.stage == AuthStage.starting) return;
    if (pending == null) {
      _cancelReconcileTimer();
      return;
    }
    if (pending.confirmed) {
      await _wipeConfirmedPending(pending);
      return;
    }
    if (!_matchesPendingSession(_api.tokens, pending)) {
      await _clearPendingIfSame(pending);
      await _maybeReleasePreserveAndTimer();
      return;
    }
    await _reconcilePendingDeletion(pending);
  }

  Future<_ReconcileOutcome> _reconcilePendingDeletion(PendingDeletion pending) {
    return _reconciling ??= _doReconcilePendingDeletion(pending)
        .whenComplete(() => _reconciling = null);
  }

  Future<_ReconcileOutcome> _abortReconciliation(
      PendingDeletion pending) async {
    if (!_matchesPendingSession(_api.tokens, pending)) {
      await _clearPendingIfSame(pending);
      await _maybeReleasePreserveAndTimer();
    } else {
      _scheduleReconcileTimer();
    }
    return _ReconcileOutcome.aborted;
  }

  Future<_ReconcileOutcome> _doReconcilePendingDeletion(
      PendingDeletion pending) async {
    if (!_matchesPendingSession(_api.tokens, pending)) {
      return _abortReconciliation(pending);
    }

    _api.preserveSessionOn401 = true;
    try {
      await _api.authGet('/v1/me');
      // Server accepted the session: account is alive.
      await _clearPendingIfSame(pending);
      await _maybeReleasePreserveAndTimer();
      return _ReconcileOutcome.alive;
    } on ApiException catch (e) {
      if (!e.fromServer || !_matchesPendingSession(_api.tokens, pending)) {
        // Local error or session changed/closed while probing: never wipe.
        return _abortReconciliation(pending);
      }
      if (e.status == 401) {
        if (e.code == 'unauthorized') {
          return _probeRefreshAfterUnauthorized(pending);
        }
        return _handleRefreshAuthError(pending, e);
      }
      // 5xx or other transient error: keep marker and retry later.
      _scheduleReconcileTimer();
      return _ReconcileOutcome.offline;
    } on SessionReplacedException {
      return _abortReconciliation(pending);
    } on NetworkException {
      _scheduleReconcileTimer();
      return _ReconcileOutcome.offline;
    }
  }

  /// `unauthorized` alone never proves deletion (e.g. concurrent rotation or
  /// lost refresh response). Perform a real refresh with the session that
  /// requested deletion to determine the outcome.
  Future<_ReconcileOutcome> _probeRefreshAfterUnauthorized(
      PendingDeletion pending) async {
    if (!_matchesPendingSession(_api.tokens, pending)) {
      return _abortReconciliation(pending);
    }
    try {
      await _api.refresh();
      // Refresh succeeded: account is alive.
      await _clearPendingIfSame(pending);
      await _maybeReleasePreserveAndTimer();
      return _ReconcileOutcome.alive;
    } on ApiException catch (e) {
      if (!e.fromServer || !_matchesPendingSession(_api.tokens, pending)) {
        return _abortReconciliation(pending);
      }
      if (e.status == 401) {
        return _handleRefreshAuthError(pending, e);
      }
      _scheduleReconcileTimer();
      return _ReconcileOutcome.offline;
    } on SessionReplacedException {
      return _abortReconciliation(pending);
    } on NetworkException {
      _scheduleReconcileTimer();
      return _ReconcileOutcome.offline;
    }
  }

  static const _maxClockSkew = Duration(minutes: 5);

  /// Only a genuine server `401 refresh_invalid` on the exact login session
  /// (`sessionId`) that sent `/v1/me/delete`, within `[-5m, 24h)`, proves
  /// deletion.
  Future<_ReconcileOutcome> _handleRefreshAuthError(
      PendingDeletion pending, ApiException e) async {
    if (!e.fromServer || !_matchesPendingSession(_api.tokens, pending)) {
      return _abortReconciliation(pending);
    }
    final age = _now().difference(pending.requestedAt);
    final withinWindow = age >= -_maxClockSkew && age < pendingDeletionWindow;
    final provesDeletion = e.code == 'refresh_invalid' && withinWindow;
    if (provesDeletion) {
      await _confirmAndWipe(pending);
      return _ReconcileOutcome.deleted;
    }
    // session_revoked, refresh_reused, or outside [-5m, 24h): outcome is not
    // proven. Never wipe local data; fall back to normal passkey sign-in.
    await _clearPendingIfSame(pending);
    await _maybeReleasePreserveAndTimer();
    if (_matchesPendingSession(_api.tokens, pending)) {
      await _endSession(SignedOutReason.sessionEnded);
    }
    return _ReconcileOutcome.unproven;
  }

  Future<void> _confirmAndWipe(PendingDeletion pending) async {
    final confirmed = pending.markConfirmed();
    await _store.savePendingDeletion(confirmed);
    await _wipeConfirmedPending(confirmed);
  }

  /// Wipes local data for a confirmed [pending] deletion. Only transitions to
  /// `signedOut(accountDeleted)` and tears down the active messenger/session
  /// when [pending.userId] is the currently signed-in account (or no account
  /// is signed in). Returns whether [pending.userId] was the active account.
  Future<bool> _wipeConfirmedPending(PendingDeletion pending) async {
    final currentUserId = state.userId ?? _api.tokens?.userId;
    final isCurrentAccount =
        currentUserId == null || currentUserId == pending.userId;
    if (isCurrentAccount) {
      _api.preserveSessionOn401 = false;
      _cancelReconcileTimer();
    }
    await ref.read(accountWiperProvider).wipe(
          pending.userId,
          isCurrentAccount: isCurrentAccount,
          expectedMarkerId: pending.id.isEmpty ? null : pending.id,
        );
    if (isCurrentAccount) {
      _activeSessionId = null;
      state = const AuthState(
        AuthStage.signedOut,
        signedOutReason: SignedOutReason.accountDeleted,
      );
    }
    return isCurrentAccount;
  }

  Future<void> _clearPendingIfSame(PendingDeletion checked) async {
    final current = await _store.loadPendingDeletion();
    if (current == null) return;
    if (checked.id.isEmpty || current.id == checked.id) {
      await _store.savePendingDeletion(null);
    }
  }

  Future<void> _maybeReleasePreserveAndTimer() async {
    if (_deletingAccount) return;
    final current = await _store.loadPendingDeletion();
    if (current == null || current.confirmed) {
      _api.preserveSessionOn401 = false;
      _cancelReconcileTimer();
    }
  }

  void _scheduleReconcileTimer() {
    if (_reconcileTimer?.isActive ?? false) return;
    final createTimer = ref.read(reconcileTimerProvider);
    _reconcileTimer = createTimer(pendingDeletionRetryInterval, (_) {
      unawaited(reconcilePendingDeletion().catchError((Object _) {}));
    });
  }

  void _cancelReconcileTimer() {
    _reconcileTimer?.cancel();
    _reconcileTimer = null;
  }

  // ---------------------------------------------------------------- session

  bool _matchesExpectedSession(
      String? expectedUserId, String? expectedSessionId) {
    if (expectedUserId != null) {
      final currentUserId = state.userId ?? _api.tokens?.userId;
      if (currentUserId != expectedUserId) return false;
    }
    if (expectedSessionId != null && expectedSessionId.isNotEmpty) {
      final currentSessionId = _api.tokens?.sessionId ?? _activeSessionId;
      if (currentSessionId != expectedSessionId) return false;
    }
    return true;
  }

  /// Call when any API call outside this controller fails with a terminal
  /// session error (`refresh_reused`, `session_revoked`, …).
  ///
  /// When [expectedUserId] (and optionally [expectedSessionId]) is provided,
  /// a late callback from a closing messenger of a previous account or session
  /// is ignored so it never signs out the currently active account.
  ///
  /// Never wipes local account data unless a valid pending deletion marker is
  /// verified. Ignored while [deleteAccount] is actively running so background
  /// 401s (from WebSocket close or in-flight syncs) do not race with deletion.
  Future<void> onSessionLost({
    String? expectedUserId,
    String? expectedSessionId,
  }) {
    if (_deletingAccount || _signingOut != null) return Future<void>.value();
    if (!_matchesExpectedSession(expectedUserId, expectedSessionId)) {
      return Future<void>.value();
    }
    if (state.stage == AuthStage.signedOut) return Future<void>.value();
    final key = (state.userId ?? _api.tokens?.userId, _api.tokens?.sessionId ?? _activeSessionId);
    final existing = _losingSession;
    if (existing != null && _losingSessionKey == key) {
      return existing;
    }
    late final Future<void> run;
    run = _doOnSessionLost(
      expectedUserId: expectedUserId,
      expectedSessionId: expectedSessionId,
    ).whenComplete(() {
      if (identical(_losingSession, run)) {
        _losingSession = null;
        _losingSessionKey = null;
      }
    });
    _losingSession = run;
    _losingSessionKey = key;
    return run;
  }

  Future<void> _doOnSessionLost({
    String? expectedUserId,
    String? expectedSessionId,
  }) async {
    if (_deletingAccount || _signingOut != null) return;
    if (!_matchesExpectedSession(expectedUserId, expectedSessionId)) return;
    if (state.stage == AuthStage.signedOut) return;
    PendingDeletion? pending;
    try {
      pending = await _store.loadPendingDeletion();
    } on Object {
      // Cannot read pending_deletion marker: never wipe local data without
      // proof, and still sign out so the user does not stay on chats without
      // a session.
      pending = null;
    }
    if (_deletingAccount || _signingOut != null) return;
    if (!_matchesExpectedSession(expectedUserId, expectedSessionId)) return;
    if (state.stage == AuthStage.signedOut) return;
    if (pending != null) {
      if (pending.confirmed) {
        final wasCurrent = await _wipeConfirmedPending(pending);
        if (!wasCurrent) {
          // Leftover wipe for another account finished; still handle the
          // current account's session loss normally without wiping it.
          await _endSession(SignedOutReason.sessionEnded);
        }
      } else if (_matchesPendingSession(_api.tokens, pending)) {
        await _reconcilePendingDeletion(pending);
      } else {
        await _endSession(SignedOutReason.sessionEnded);
      }
      return;
    }
    await _endSession(SignedOutReason.sessionEnded);
  }

  /// Signs out. The device credentials and keys stay on the phone, so signing in
  /// again binds the session to the same device without re-registration.
  /// Concurrent calls while a sign-out is already running share the same run.
  Future<void> signOut() =>
      _signingOut ??= _doSignOut().whenComplete(() => _signingOut = null);

  Future<void> _doSignOut() async {
    _api.preserveSessionOn401 = false;
    _cancelReconcileTimer();
    await ref.read(signOutHookProvider).run();
    await _api.logout();
    _activeSessionId = null;
    state = const AuthState(AuthStage.signedOut);
  }

  Future<void> _endSession(SignedOutReason reason) async {
    if (_signingOut != null) return;
    _api.preserveSessionOn401 = false;
    _cancelReconcileTimer();
    try {
      await _api.setSession(null);
    } on Object {
      // Storage write failed: still clear in-memory tokens and leave the chats
      // screen so the user is not stuck without a session.
      _api.restore(null);
    }
    if (_signingOut != null || state.stage == AuthStage.signedOut) return;
    _activeSessionId = null;
    state = AuthState(AuthStage.signedOut, signedOutReason: reason);
  }
}

enum _ReconcileOutcome { alive, deleted, unproven, offline, aborted }
