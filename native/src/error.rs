//! Typed errors crossing the FFI boundary.
//!
//! Dart turns a [`SignalError`] into a typed exception by its [`SignalErrorKind`]
//! (see `lib/crypto/signal_errors.dart`).

use libsignal_protocol::SignalProtocolError;

/// What went wrong, coarse enough for the app to react to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SignalErrorKind {
    /// The remote identity key is not the one we know for this address
    /// (stored identity, or the contact's key from the server).
    UntrustedIdentity,
    /// Malformed, forged or otherwise undecryptable message (bad format, MAC,
    /// signature, version, reused last-resort base key, ...).
    InvalidMessage,
    /// A message that was already decrypted (old counter).
    DuplicateMessage,
    /// The message refers to a one-time prekey, signed prekey or Kyber prekey
    /// that this device does not have (any more).
    InvalidKeyId,
    /// No session (or sender key state) for the address.
    SessionNotFound,
    /// The store snapshot was loaded for another address than the operation
    /// asked for. A bug in the caller; nothing was decrypted.
    AddressMismatch,
    /// Anything else (corrupt stored state, unexpected libsignal error).
    Internal,
    /// A scanned safety-number code has another fingerprint version than
    /// this app computes.
    FingerprintVersionMismatch,
    /// A scanned safety-number code (or a key or id given to compute one)
    /// is not in the expected format.
    InvalidFingerprint,
}

#[derive(Debug, Clone)]
pub struct SignalError {
    pub kind: SignalErrorKind,
    pub message: String,
}

impl SignalError {
    pub(crate) fn new(kind: SignalErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
        }
    }

    pub(crate) fn invalid_message(message: impl Into<String>) -> Self {
        Self::new(SignalErrorKind::InvalidMessage, message)
    }

    pub(crate) fn internal(message: impl Into<String>) -> Self {
        Self::new(SignalErrorKind::Internal, message)
    }
}

impl std::fmt::Display for SignalError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?}: {}", self.kind, self.message)
    }
}

/// A stored record (session, identity, prekey, sender key) or the local
/// identity key pair could not be decoded: local state is damaged.
#[derive(Debug)]
pub(crate) struct StoreCorruptError(pub String);

impl std::fmt::Display for StoreCorruptError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "corrupt stored record: {}", self.0)
    }
}

impl std::error::Error for StoreCorruptError {}

/// Returned by the snapshot stores (wrapped in
/// `SignalProtocolError::ApplicationCallbackError`) when libsignal asks for
/// an address the snapshot was not loaded for.
#[derive(Debug)]
pub(crate) struct AddressMismatchError(pub String);

impl std::fmt::Display for AddressMismatchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "store snapshot address mismatch: {}", self.0)
    }
}

impl std::error::Error for AddressMismatchError {}

impl From<libsignal_protocol::FingerprintError> for SignalError {
    fn from(e: libsignal_protocol::FingerprintError) -> Self {
        use libsignal_protocol::FingerprintError as E;
        let kind = match &e {
            E::VersionMismatch { .. } => SignalErrorKind::FingerprintVersionMismatch,
            E::ParsingError(_) | E::InvalidIterationCount(_) => SignalErrorKind::InvalidFingerprint,
        };
        SignalError::new(kind, e.to_string())
    }
}

impl From<SignalProtocolError> for SignalError {
    fn from(e: SignalProtocolError) -> Self {
        use SignalErrorKind as K;
        use SignalProtocolError as E;
        let kind = match &e {
            E::UntrustedIdentity(_) => K::UntrustedIdentity,
            E::DuplicatedMessage(..) => K::DuplicateMessage,
            E::InvalidPreKeyId | E::InvalidSignedPreKeyId | E::InvalidKyberPreKeyId => {
                K::InvalidKeyId
            }
            E::SessionNotFound(_) | E::NoSenderKeyState { .. } => K::SessionNotFound,
            E::ApplicationCallbackError(_, source) => {
                let source: &(dyn std::error::Error + 'static) = source.as_ref();
                if source.is::<AddressMismatchError>() {
                    K::AddressMismatch
                } else if source.is::<StoreCorruptError>() {
                    K::Internal
                } else {
                    K::Internal
                }
            }
            E::InvalidProtobufEncoding
            | E::CiphertextMessageTooShort(_)
            | E::LegacyCiphertextVersion(_)
            | E::UnrecognizedCiphertextVersion(_)
            | E::UnrecognizedMessageVersion(_)
            | E::NoKeyTypeIdentifier
            | E::BadKeyType(_)
            | E::BadKeyLength(..)
            | E::InvalidKeyAgreement
            | E::SignatureValidationFailed
            | E::InvalidMacKeyLength(_)
            | E::InvalidSenderKeySession { .. }
            | E::InvalidRegistrationId(..)
            | E::InvalidMessage(..)
            | E::InvalidSealedSenderMessage(_)
            | E::UnknownSealedSenderVersion(_)
            | E::BadKEMKeyType(_)
            | E::WrongKEMKeyType(..)
            | E::BadKEMKeyLength(..)
            | E::BadKEMPublicKey(_)
            | E::BadKEMCiphertextLength(..) => K::InvalidMessage,
            _ => K::Internal,
        };
        SignalError::new(kind, e.to_string())
    }
}
