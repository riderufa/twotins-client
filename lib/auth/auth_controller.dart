import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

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

/// Thrown by [AuthController.deleteAccount] when the user selected a passkey
/// belonging to a different account during re-authentication.
class WrongAccountPasskeyException implements Exception {
  const WrongAccountPasskeyException();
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
  DeviceKeyStore get _keys => ref.read(deviceKeyStoreProvider);
  PasskeyGateway get _passkeys => ref.read(passkeyGatewayProvider);
  DateTime Function() get _now => ref.read(clockProvider);
  Future<void>? _signingOut;
  Future<bool>? _deleting;
  Future<_ReconcileOutcome>? _reconciling;
  bool _deletingAccount = false;

  /// Window during which `401 unauthorized` / `401 refresh_invalid` after a
  /// pending deletion request proves the account was deleted (after 24 hours,
  /// server cleanup deletes revoked sessions too, so the same 401 is ambiguous).
  static const pendingDeletionWindow = Duration(hours: 24);

  @override
  AuthState build() {
    scheduleMicrotask(_start);
    return const AuthState(AuthStage.starting);
  }

  Future<void> _start() async {
    final pending = await _store.loadPendingDeletion();
    final tokens = await _store.loadSession();
    _api.restore(tokens);

    if (pending != null) {
      if (pending.confirmed) {
        await ref.read(accountWiperProvider).wipe(pending.userId);
        if (tokens == null || tokens.userId == pending.userId) {
          _api.preserveSessionOn401 = false;
          state = const AuthState(
            AuthStage.signedOut,
            signedOutReason: SignedOutReason.accountDeleted,
          );
          return;
        }
      } else if (tokens == null || tokens.userId != pending.userId) {
        // Cannot verify with the server: outcome is unproven, never wipe.
        await _store.savePendingDeletion(null);
      } else {
        _api.preserveSessionOn401 = true;
        final outcome = await _reconcilePendingDeletion(pending);
        switch (outcome) {
          case _ReconcileOutcome.deleted:
            return;
          case _ReconcileOutcome.unproven:
            return;
          case _ReconcileOutcome.alive:
          case _ReconcileOutcome.offline:
            // Alive: marker cleared. Offline: marker kept for later check,
            // continue normal startup so the app does not hang.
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
    final credential = await _passkeys
        .create((opts['options'] as Map).cast<String, dynamic>());
    final j = await _api.post('/v1/passkeys/register/finish', {
      'ceremony_id': opts['ceremony_id'],
      'credential': credential,
    });
    // A fresh account cannot have device keys from someone else.
    await _store.saveDevice(null);
    await _onSession(SessionTokens.fromJson(j));
  }

  // ---------------------------------------------------------------- sign-in

  Future<void> signIn() async {
    await _onSession(await _passkeyLogin(await _store.loadDevice()));
  }

  Future<SessionTokens> _passkeyLogin(DeviceCredentials? device) async {
    final opts = await _api.post('/v1/passkeys/login/options');
    final credential =
        await _passkeys.get((opts['options'] as Map).cast<String, dynamic>());
    final j = await _api.post('/v1/passkeys/login/finish', {
      'ceremony_id': opts['ceremony_id'],
      'credential': credential,
      if (device != null) 'device_id': device.deviceId,
      if (device != null) 'device_secret': device.deviceSecret,
    });
    return SessionTokens.fromJson(j);
  }

  Future<void> _onSession(SessionTokens tokens) async {
    _api.preserveSessionOn401 = false;
    final pending = await _store.loadPendingDeletion();
    if (pending != null && !pending.confirmed) {
      // A fresh passkey login/signup proves the account is alive (or belongs
      // to a different account whose old unconfirmed marker cannot be verified).
      await _store.savePendingDeletion(null);
    }
    await _api.setSession(tokens);
    if (await _isBoundHere(tokens)) {
      state = AuthState(AuthStage.ready,
          userId: tokens.userId, deviceId: tokens.deviceId);
    } else {
      await _setupDevice();
    }
  }

  Future<bool> _isBoundHere(SessionTokens t) async {
    if (t.deviceId == null) return false;
    final device = await _store.loadDevice();
    return device != null &&
        device.userId == t.userId &&
        device.deviceId == t.deviceId &&
        await _keys.active() != null;
  }

  // ---------------------------------------------------------------- device

  /// Registers this phone as the account's device (first device of the account).
  Future<void> retryDeviceSetup() => _setupDevice();

  Future<void> _setupDevice() async {
    final userId = _api.tokens?.userId;
    state = AuthState(AuthStage.deviceSetup, userId: userId, busy: true);
    try {
      // Generated once and reused on every retry: a retry with the same
      // identity key is idempotent on the server.
      final keys = await _keys.pendingOrGenerate();
      final j = await _api.authPost('/v1/devices', keys.toApi());
      await _bound(j, keys);
    } on ApiException catch (e) {
      if (e.code == 'device_exists') {
        state = AuthState(AuthStage.deviceConflict, userId: userId);
      } else {
        await _fail(AuthStage.deviceSetup, e);
      }
    } on Object catch (e) {
      await _fail(AuthStage.deviceSetup, e);
    }
  }

  /// Replaces the account's active device with this phone. The old phone is
  /// signed out, its undelivered messages are dropped, contacts see a new key.
  /// Needs a passkey ceremony within the last 5 minutes: asks for one if needed.
  Future<void> replaceDevice() async {
    final userId = _api.tokens?.userId;
    state = AuthState(AuthStage.deviceConflict, userId: userId, busy: true);
    try {
      final keys = await _keys.pendingOrGenerate();
      Map<String, dynamic> j;
      try {
        j = await _api.authPost('/v1/devices/replace', keys.toApi());
      } on ApiException catch (e) {
        if (e.code != 'fresh_auth_required') rethrow;
        await _api.setSession(await _passkeyLogin(null));
        j = await _api.authPost('/v1/devices/replace', keys.toApi());
      }
      await _bound(j, keys);
    } on PasskeyException catch (e) {
      if (e.failure == PasskeyFailure.cancelled) {
        state = AuthState(AuthStage.deviceConflict, userId: userId);
      } else {
        await _fail(AuthStage.deviceConflict, e);
      }
    } on Object catch (e) {
      await _fail(AuthStage.deviceConflict, e);
    }
  }

  Future<void> _bound(Map<String, dynamic> j, DeviceKeyMaterial keys) async {
    final tokens = _api.tokens!;
    final deviceId = j['device_id'] as String;
    // The secret is returned once: store it before anything else.
    await _store.saveDevice(DeviceCredentials(
        tokens.userId, deviceId, j['device_secret'] as String));
    await _keys.activate(keys);
    await _api.setSession(tokens.withDevice(deviceId));
    state = AuthState(AuthStage.ready, userId: tokens.userId, deviceId: deviceId);
  }

  Future<void> _fail(AuthStage stage, Object e) async {
    if (e is ApiException && e.isSessionTerminal) {
      await onSessionLost();
      return;
    }
    if (e is ApiException && e.code == 'device_already_bound') {
      // The server holds a different identity for this session's device:
      // the local keys are gone. Start over with a clean device state.
      await _store.saveDevice(null);
      await _endSession(SignedOutReason.sessionEnded);
      return;
    }
    state = AuthState(stage, userId: _api.tokens?.userId, error: e);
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
    final targetUserId = state.userId ?? _api.tokens?.userId;
    if (targetUserId == null) return false;

    // 1. Always request a fresh passkey ceremony. Pass local device credentials
    // only when they belong to targetUserId so a failed delete keeps this phone
    // bound to the same device (and never leaks another account's credentials).
    final storedDevice = await _store.loadDevice();
    final matchingDevice =
        storedDevice != null && storedDevice.userId == targetUserId
            ? storedDevice
            : null;
    final SessionTokens fresh;
    try {
      fresh = await _passkeyLogin(matchingDevice);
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

    // 3. Install the fresh session (still bound to the same device if ready, or
    // unbound if on DeviceConflictScreen).
    await _api.setSession(fresh);

    // 4. Persist the pending-deletion marker BEFORE sending the delete request,
    // and protect the session from background 401s while the request is in
    // flight.
    final requestedAt = _now();
    final pending = PendingDeletion(targetUserId, requestedAt);
    await _store.savePendingDeletion(pending);
    _deletingAccount = true;
    _api.preserveSessionOn401 = true;

    var keepPreserveOn401 = false;
    try {
      await _api.authPost('/v1/me/delete', {'user_id': targetUserId});
      await _confirmAndWipe(pending);
      return true;
    } on ApiException catch (e) {
      if (e.status == 401) {
        final outcome = await _handleProbeAuthError(pending, e);
        return outcome == _ReconcileOutcome.deleted;
      }
      if (e.status >= 400 && e.status < 500) {
        // Definitive rejection (e.g. fresh_auth_required, validation_failed):
        // account is alive.
        await _store.savePendingDeletion(null);
        rethrow;
      }
      // 5xx: response may have been lost after commit. Probe immediately.
      final outcome = await _reconcilePendingDeletion(pending);
      switch (outcome) {
        case _ReconcileOutcome.deleted:
          return true;
        case _ReconcileOutcome.unproven:
          return false;
        case _ReconcileOutcome.alive:
          rethrow;
        case _ReconcileOutcome.offline:
          keepPreserveOn401 = true;
          rethrow;
      }
    } on NetworkException {
      // Response lost or network dropped: probe immediately.
      final outcome = await _reconcilePendingDeletion(pending);
      switch (outcome) {
        case _ReconcileOutcome.deleted:
          return true;
        case _ReconcileOutcome.unproven:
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
        _api.preserveSessionOn401 = false;
      }
    }
  }

  /// Checks any pending unconfirmed deletion marker against the server (e.g.
  /// after returning to foreground once network is back).
  Future<void> reconcilePendingDeletion() async {
    if (_deletingAccount) return;
    final pending = await _store.loadPendingDeletion();
    if (pending == null) return;
    if (pending.confirmed) {
      await _wipeAndFinish(pending.userId);
      return;
    }
    if (_api.tokens?.userId != pending.userId) {
      await _store.savePendingDeletion(null);
      _api.preserveSessionOn401 = false;
      return;
    }
    await _reconcilePendingDeletion(pending);
  }

  Future<_ReconcileOutcome> _reconcilePendingDeletion(PendingDeletion pending) {
    return _reconciling ??=
        _doReconcilePendingDeletion(pending).whenComplete(() => _reconciling = null);
  }

  Future<_ReconcileOutcome> _doReconcilePendingDeletion(
      PendingDeletion pending) async {
    _api.preserveSessionOn401 = true;
    try {
      await _api.authGet('/v1/me');
      // Server accepted the session: account is alive.
      await _store.savePendingDeletion(null);
      _api.preserveSessionOn401 = false;
      return _ReconcileOutcome.alive;
    } on ApiException catch (e) {
      if (e.status == 401) {
        return _handleProbeAuthError(pending, e);
      }
      // 5xx or other transient error: keep marker and check later.
      return _ReconcileOutcome.offline;
    } on NetworkException {
      return _ReconcileOutcome.offline;
    }
  }

  static const _maxClockSkew = Duration(minutes: 5);

  Future<_ReconcileOutcome> _handleProbeAuthError(
      PendingDeletion pending, ApiException e) async {
    final age = _now().difference(pending.requestedAt);
    final withinWindow = age >= -_maxClockSkew && age < pendingDeletionWindow;
    final provesDeletion =
        (e.code == 'unauthorized' || e.code == 'refresh_invalid') &&
            withinWindow;
    if (provesDeletion) {
      await _confirmAndWipe(pending);
      return _ReconcileOutcome.deleted;
    }
    // session_revoked, refresh_reused, or >= 24h: outcome is not proven.
    // Never wipe local data; fall back to normal passkey sign-in.
    await _store.savePendingDeletion(null);
    _api.preserveSessionOn401 = false;
    await _endSession(SignedOutReason.sessionEnded);
    return _ReconcileOutcome.unproven;
  }

  Future<void> _confirmAndWipe(PendingDeletion pending) async {
    await _store.savePendingDeletion(pending.markConfirmed());
    await _wipeAndFinish(pending.userId);
  }

  Future<void> _wipeAndFinish(String userId) async {
    _api.preserveSessionOn401 = false;
    await ref.read(accountWiperProvider).wipe(userId);
    state = const AuthState(
      AuthStage.signedOut,
      signedOutReason: SignedOutReason.accountDeleted,
    );
  }

  // ---------------------------------------------------------------- session

  /// Call when any API call outside this controller fails with a terminal
  /// session error (`refresh_reused`, `session_revoked`, …).
  ///
  /// Never wipes local account data unless a valid pending deletion marker is
  /// verified. Ignored while [deleteAccount] is actively running so background
  /// 401s (from WebSocket close or in-flight syncs) do not race with deletion.
  Future<void> onSessionLost() async {
    if (_deletingAccount) return;
    final pending = await _store.loadPendingDeletion();
    if (pending != null) {
      if (pending.confirmed) {
        await _wipeAndFinish(pending.userId);
      } else if (_api.tokens?.userId == pending.userId) {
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
    await ref.read(signOutHookProvider).run();
    await _api.logout();
    state = const AuthState(AuthStage.signedOut);
  }

  Future<void> _endSession(SignedOutReason reason) async {
    await _api.setSession(null);
    state = AuthState(AuthStage.signedOut, signedOutReason: reason);
  }
}

enum _ReconcileOutcome { alive, deleted, unproven, offline }
