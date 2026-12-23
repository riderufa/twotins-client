import 'dart:typed_data';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show PanicException;

import 'native/error.dart';

/// A typed error of the crypto core (libsignal in Rust).
///
/// Everything thrown by a protocol operation of [SignalStore] is either one of
/// these (the message or the stored protocol state is the problem) or a
/// database error from SQLite (the phone is the problem).
sealed class SignalProtocolException implements Exception {
  const SignalProtocolException(this.message);
  final String message;

  /// Maps an error that crossed the FFI boundary to its typed exception.
  static SignalProtocolException from(SignalError e) => switch (e.kind) {
        SignalErrorKind.untrustedIdentity =>
          UntrustedIdentityException(e.message),
        SignalErrorKind.invalidMessage => InvalidMessageException(e.message),
        SignalErrorKind.duplicateMessage =>
          DuplicateMessageException(e.message),
        SignalErrorKind.invalidKeyId => InvalidKeyIdException(e.message),
        SignalErrorKind.sessionNotFound => SessionNotFoundException(e.message),
        SignalErrorKind.addressMismatch => AddressMismatchException(e.message),
        SignalErrorKind.internal => SignalInternalException(e.message),
        SignalErrorKind.fingerprintVersionMismatch =>
          FingerprintVersionException(e.message),
        SignalErrorKind.invalidFingerprint =>
          InvalidFingerprintException(e.message),
      };

  @override
  String toString() => '$runtimeType: $message';
}

/// The remote identity key differs from the one known for the address: the
/// stored one, or before the first session the contact's key from the server.
class UntrustedIdentityException extends SignalProtocolException {
  const UntrustedIdentityException(super.message, {this.identityKey});

  /// The key the remote side presented, when known (PreKey messages).
  final Uint8List? identityKey;

  UntrustedIdentityException withIdentityKey(Uint8List? key) =>
      UntrustedIdentityException(message, identityKey: key);
}

/// Malformed, forged or otherwise undecryptable message.
class InvalidMessageException extends SignalProtocolException {
  const InvalidMessageException(super.message);
}

/// The message was already decrypted.
class DuplicateMessageException extends SignalProtocolException {
  const DuplicateMessageException(super.message);
}

/// The message refers to a (Kyber / signed / one-time) prekey this device does not have.
class InvalidKeyIdException extends SignalProtocolException {
  const InvalidKeyIdException(super.message);
}

/// No session for the address.
class SessionNotFoundException extends SignalProtocolException {
  const SessionNotFoundException(super.message);
}

/// The store snapshot belongs to another address than the operation (a bug).
class AddressMismatchException extends SignalProtocolException {
  const AddressMismatchException(super.message);
}

/// Unexpected failure inside the crypto core (corrupt state, panic).
class SignalInternalException extends SignalProtocolException {
  const SignalInternalException(super.message);
}

/// A scanned safety-number code has another version than this app's.
class FingerprintVersionException extends SignalProtocolException {
  const FingerprintVersionException(super.message);
}

/// A scanned safety-number code (or a key or id to compute one) is not in
/// the expected format.
class InvalidFingerprintException extends SignalProtocolException {
  const InvalidFingerprintException(super.message);
}

/// Runs a synchronous FFI call and converts its errors to [SignalProtocolException].
T signalCall<T>(T Function() call) {
  try {
    return call();
  } on SignalError catch (e) {
    throw SignalProtocolException.from(e);
  } on PanicException catch (e) {
    throw SignalInternalException('panic: ${e.message}');
  }
}

/// Async variant of [signalCall] for FFI calls that run on a worker thread.
Future<T> signalCallAsync<T>(Future<T> Function() call) async {
  try {
    return await call();
  } on SignalError catch (e) {
    throw SignalProtocolException.from(e);
  } on PanicException catch (e) {
    throw SignalInternalException('panic: ${e.message}');
  }
}
