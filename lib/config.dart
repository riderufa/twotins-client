import 'package:flutter/foundation.dart' show kDebugMode;

/// Build-time configuration.
///
/// Pass with `--dart-define=API_BASE_URL=https://api.example.com`.
/// Passkeys work only on an HTTPS domain associated with the app
/// (assetlinks.json / apple-app-site-association are served by the backend).
const String apiBaseUrl = String.fromEnvironment(
  'API_BASE_URL',
  defaultValue: 'http://localhost:8080',
);

/// Raw `--dart-define=DEV_PASSKEY=true` build flag.
const bool devPasskeyFlag = bool.fromEnvironment(
  'DEV_PASSKEY',
  defaultValue: false,
);

/// WebAuthn origin emitted by the dev software passkey in `clientDataJSON`.
/// Must match the server's `WEBAUTHN_ORIGINS`.
const String devPasskeyOrigin = String.fromEnvironment(
  'DEV_PASSKEY_ORIGIN',
  defaultValue: 'http://localhost:8080',
);

/// Compile-time constant: `true` only in debug builds with `DEV_PASSKEY=true`.
/// Because `kDebugMode` is `const false` in release and profile builds, Dart's
/// tree shaker eliminates the dev passkey code from non-debug builds.
const bool devPasskeyEnabled = kDebugMode && devPasskeyFlag;

/// Validates whether the software dev passkey may be used for the given build
/// mode and `DEV_PASSKEY` flag.
///
/// Throws [StateError] if [flag] is set in a non-debug (release or profile)
/// build so a misconfigured build fails fast instead of silently ignoring it.
bool resolveDevPasskey({required bool isDebug, required bool flag}) {
  if (!flag) return false;
  if (!isDebug) {
    throw StateError(
      'DEV_PASSKEY=true is only allowed in debug builds '
      '(refusing to run in release or profile mode).',
    );
  }
  return true;
}

/// This app's version, sent as `X-Client-Version` on every request so the
/// server can ask outdated apps to update (`426 client_update_required`).
/// Must equal `version` in pubspec.yaml without the `+build` part (checked by
/// test/api_client_test.dart).
const String appVersion = '1.0.0';
