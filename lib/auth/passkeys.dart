import 'package:passkeys/authenticator.dart';
import 'package:passkeys/types.dart';

/// Why the system passkey dialog did not return a credential.
enum PasskeyFailure {
  /// The user closed the dialog: not an error, just stay on the screen.
  cancelled,

  /// No passkey for this service on the phone (or in the synced account).
  noCredentials,

  /// The app is not associated with the server's domain
  /// (assetlinks.json / apple-app-site-association, RP ID).
  domainNotAssociated,

  /// The OS or device does not support passkeys (Android < 9, no screen lock, …).
  unsupported,

  /// Android: no Google account / password manager to store the passkey.
  noProvider,

  timeout,
  other,
}

class PasskeyException implements Exception {
  PasskeyException(this.failure, [this.detail]);
  final PasskeyFailure failure;
  final String? detail;
  @override
  String toString() => 'PasskeyException($failure, $detail)';
}

/// Runs WebAuthn ceremonies with the platform authenticator. Takes and returns
/// the WebAuthn JSON objects exactly as the server sends and expects them.
abstract class PasskeyGateway {
  Future<Map<String, dynamic>> create(Map<String, dynamic> creationOptions);
  Future<Map<String, dynamic>> get(Map<String, dynamic> requestOptions);
}

class PlatformPasskeyGateway implements PasskeyGateway {
  PlatformPasskeyGateway([PasskeyAuthenticator? authenticator])
      : _auth = authenticator ?? PasskeyAuthenticator();

  final PasskeyAuthenticator _auth;

  @override
  Future<Map<String, dynamic>> create(Map<String, dynamic> options) =>
      _guard(() async {
        final res =
            await _auth.register(RegisterRequestType.fromJson(options));
        return res.toJson();
      });

  @override
  Future<Map<String, dynamic>> get(Map<String, dynamic> options) =>
      _guard(() async {
        final res = await _auth.authenticate(AuthenticateRequestType.fromJson(
          options,
          // Also offer passkeys from another device (QR / hybrid): a new phone
          // may not have the synced passkey yet.
          preferImmediatelyAvailableCredentials: false,
        ));
        return res.toJson();
      });

  Future<T> _guard<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on PasskeyAuthCancelledException {
      throw PasskeyException(PasskeyFailure.cancelled);
    } on NoCredentialsAvailableException {
      throw PasskeyException(PasskeyFailure.noCredentials);
    } on DomainNotAssociatedException catch (e) {
      throw PasskeyException(PasskeyFailure.domainNotAssociated, e.message);
    } on DeviceNotSupportedException {
      throw PasskeyException(PasskeyFailure.unsupported);
    } on PasskeyUnsupportedException catch (e) {
      throw PasskeyException(PasskeyFailure.unsupported, e.message);
    } on MissingGoogleSignInException {
      throw PasskeyException(PasskeyFailure.noProvider);
    } on SyncAccountNotAvailableException {
      throw PasskeyException(PasskeyFailure.noProvider);
    } on NoCreateOptionException catch (e) {
      throw PasskeyException(PasskeyFailure.noProvider, e.message);
    } on TimeoutException catch (e) {
      throw PasskeyException(PasskeyFailure.timeout, e.message);
    } on AuthenticatorException catch (e) {
      throw PasskeyException(PasskeyFailure.other, e.toString());
    }
  }
}
