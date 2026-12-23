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

/// Why the user landed on the welcome screen without asking to.
enum SignedOutReason { sessionEnded }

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
  Future<void>? _signingOut;

  @override
  AuthState build() {
    scheduleMicrotask(_start);
    return const AuthState(AuthStage.starting);
  }

  Future<void> _start() async {
    final tokens = await _store.loadSession();
    _api.restore(tokens);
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
      await _endSession(SignedOutReason.sessionEnded);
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

  // ---------------------------------------------------------------- session

  /// Call when any API call outside this controller fails with a terminal
  /// session error (`refresh_reused`, `session_revoked`, …).
  Future<void> onSessionLost() => _endSession(SignedOutReason.sessionEnded);

  /// Signs out. The device credentials and keys stay on the phone, so signing in
  /// again binds the session to the same device without re-registration.
  /// Concurrent calls while a sign-out is already running share the same run.
  Future<void> signOut() =>
      _signingOut ??= _doSignOut().whenComplete(() => _signingOut = null);

  Future<void> _doSignOut() async {
    await ref.read(signOutHookProvider).run();
    await _api.logout();
    state = const AuthState(AuthStage.signedOut);
  }

  Future<void> _endSession(SignedOutReason reason) async {
    await _api.setSession(null);
    state = AuthState(AuthStage.signedOut, signedOutReason: reason);
  }
}
