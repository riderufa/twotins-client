//! In-memory libsignal stores for one operation.
//!
//! Dart reads the rows an operation needs from SQLCipher into a
//! [`StoreSnapshot`], Rust runs libsignal against these stores, and the
//! mutations come back as a [`StoreDelta`] that Dart writes in the same SQLite
//! transaction as the app's own rows (message, outbox, dedup mark).
//!
//! A snapshot holds the session and identity of exactly one remote address.
//! Every store call checks the address libsignal asks for against it, so a
//! snapshot loaded for one contact can never be used for another one.

use async_trait::async_trait;
use libsignal_protocol::{
    CiphertextMessageType, DeviceId, Direction, GenericSignedPreKey, IdentityChange, IdentityKey,
    IdentityKeyPair, IdentityKeyStore, KyberPreKeyId, KyberPreKeyRecord, KyberPreKeyStore,
    PreKeyId, PreKeyRecord, PreKeyStore, ProtocolAddress, PublicKey, SenderKeyRecord,
    SenderKeyStore, SessionRecord, SessionStore, SignalProtocolError, SignedPreKeyId,
    SignedPreKeyRecord, SignedPreKeyStore,
};
use uuid::Uuid;

use crate::error::{AddressMismatchError, SignalError, StoreCorruptError};

/// Preloaded rows from SQLCipher for a single protocol operation.
#[derive(Debug, Clone)]
pub struct StoreSnapshot {
    pub identity_key_pair: Vec<u8>,
    pub registration_id: u32,
    /// The remote address `session` and the identities belong to
    /// (`None` for operations without a remote, e.g. sender keys).
    pub remote_name: Option<String>,
    pub remote_device_id: u32,
    pub session: Option<Vec<u8>>,
    /// The identity key stored for the address (`identities` table).
    pub remote_identity: Option<Vec<u8>>,
    /// The contact's identity key as the server reported it (`contacts`
    /// table), used when nothing is stored yet. With neither key the remote
    /// identity is untrusted.
    pub expected_identity: Option<Vec<u8>>,
    pub pre_key_id: Option<u32>,
    pub pre_key_record: Option<Vec<u8>>,
    pub signed_pre_key_id: Option<u32>,
    pub signed_pre_key_record: Option<Vec<u8>>,
    pub kyber_pre_key_id: Option<u32>,
    pub kyber_pre_key_record: Option<Vec<u8>>,
    pub kyber_pre_key_is_last_resort: bool,
    pub kyber_used_base_keys: Vec<Vec<u8>>,
    pub sender_key: Option<Vec<u8>>,
}

/// Buffered protocol state mutations produced by a single operation.
/// Dart flushes these together with message/outbox rows in one SQLCipher transaction.
#[derive(Debug, Clone, Default)]
pub struct StoreDelta {
    pub session: Option<Vec<u8>>,
    pub remote_identity: Option<Vec<u8>>,
    pub remove_pre_key_id: Option<u32>,
    pub remove_kyber_pre_key_id: Option<u32>,
    pub mark_kyber_last_resort_used_id: Option<u32>,
    pub mark_kyber_last_resort_ec_id: Option<u32>,
    pub mark_kyber_last_resort_base_key: Option<Vec<u8>>,
    pub sender_key: Option<Vec<u8>>,
}

/// Split transactional stores so libsignal functions can borrow each trait mutably
/// at the same time without RefCell or unsafe code.
pub struct TxStores {
    pub identity: IdentityPart,
    pub session: SessionPart,
    pub pre_key: PreKeyPart,
    pub signed_pre_key: SignedPreKeyPart,
    pub kyber_pre_key: KyberPreKeyPart,
    pub sender_key: SenderKeyPart,
}

fn mismatch(method: &'static str, detail: String) -> SignalProtocolError {
    SignalProtocolError::ApplicationCallbackError(method, Box::new(AddressMismatchError(detail)))
}

/// Decoding a stored record failed: report damaged local state (`Internal`),
/// not a bad message.
fn corrupt(what: &'static str) -> impl FnOnce(SignalProtocolError) -> SignalProtocolError {
    move |e| {
        SignalProtocolError::ApplicationCallbackError(what, Box::new(StoreCorruptError(format!("{what}: {e}"))))
    }
}

/// The address a snapshot was loaded for.
#[derive(Clone)]
struct Expected(Option<ProtocolAddress>);

impl Expected {
    fn check(&self, method: &'static str, asked: &ProtocolAddress) -> Result<(), SignalProtocolError> {
        match &self.0 {
            Some(a) if a == asked => Ok(()),
            Some(a) => Err(mismatch(method, format!("loaded {a}, asked for {asked}"))),
            None => Err(mismatch(method, format!("no address loaded, asked for {asked}"))),
        }
    }
}

impl TxStores {
    pub fn from_snapshot(s: StoreSnapshot) -> Result<Self, SignalError> {
        let identity = IdentityKeyPair::try_from(s.identity_key_pair.as_slice())
            .map_err(|e| SignalError::internal(format!("local identity key pair: {e}")))?;
        let expected = match s.remote_name {
            None => Expected(None),
            Some(name) => {
                let dev = DeviceId::try_from(s.remote_device_id)
                    .map_err(|e| SignalError::internal(format!("snapshot device id: {e}")))?;
                Expected(Some(ProtocolAddress::new(name, dev)))
            }
        };
        Ok(Self {
            identity: IdentityPart {
                expected: expected.clone(),
                identity,
                registration_id: s.registration_id,
                remote_identity: s.remote_identity,
                expected_identity: s.expected_identity,
                updated: None,
            },
            session: SessionPart {
                expected,
                session: s.session,
                updated: None,
            },
            pre_key: PreKeyPart {
                entry: s.pre_key_id.zip(s.pre_key_record),
                removed: None,
            },
            signed_pre_key: SignedPreKeyPart {
                entry: s.signed_pre_key_id.zip(s.signed_pre_key_record),
            },
            kyber_pre_key: KyberPreKeyPart {
                entry: s
                    .kyber_pre_key_id
                    .zip(s.kyber_pre_key_record)
                    .map(|(id, rec)| (id, rec, s.kyber_pre_key_is_last_resort)),
                used_base_keys: s.kyber_used_base_keys,
                removed: None,
                marked_last_resort: None,
            },
            sender_key: SenderKeyPart {
                expected: None,
                record: s.sender_key,
                updated: None,
            },
        })
    }

    /// Fails with `AddressMismatch` unless the snapshot was loaded for `addr`.
    pub fn require_remote(&self, addr: &ProtocolAddress) -> Result<(), SignalError> {
        self.session.expected.check("require_remote", addr)?;
        Ok(())
    }

    pub fn with_expected_sender_key(mut self, sender: ProtocolAddress, dist_id: Uuid) -> Self {
        self.sender_key.expected = Some((sender, dist_id));
        self
    }

    pub fn into_delta(self) -> StoreDelta {
        let (lr_id, lr_ec, lr_base) = match self.kyber_pre_key.marked_last_resort {
            Some((id, ec, base)) => (Some(id), Some(ec), Some(base)),
            None => (None, None, None),
        };
        StoreDelta {
            session: self.session.updated,
            remote_identity: self.identity.updated,
            remove_pre_key_id: self.pre_key.removed,
            remove_kyber_pre_key_id: self.kyber_pre_key.removed,
            mark_kyber_last_resort_used_id: lr_id,
            mark_kyber_last_resort_ec_id: lr_ec,
            mark_kyber_last_resort_base_key: lr_base,
            sender_key: self.sender_key.updated,
        }
    }
}

pub struct IdentityPart {
    expected: Expected,
    identity: IdentityKeyPair,
    registration_id: u32,
    remote_identity: Option<Vec<u8>>,
    expected_identity: Option<Vec<u8>>,
    updated: Option<Vec<u8>>,
}

#[async_trait(?Send)]
impl IdentityKeyStore for IdentityPart {
    async fn get_identity_key_pair(&self) -> Result<IdentityKeyPair, SignalProtocolError> {
        Ok(self.identity)
    }

    async fn get_local_registration_id(&self) -> Result<u32, SignalProtocolError> {
        Ok(self.registration_id)
    }

    async fn save_identity(
        &mut self,
        address: &ProtocolAddress,
        identity: &IdentityKey,
    ) -> Result<IdentityChange, SignalProtocolError> {
        self.expected.check("save_identity", address)?;
        let key_bytes = identity.serialize().to_vec();
        let replaced = match &self.remote_identity {
            Some(existing) if existing == &key_bytes => return Ok(IdentityChange::NewOrUnchanged),
            Some(_) => true,
            None => false,
        };
        self.remote_identity = Some(key_bytes.clone());
        self.updated = Some(key_bytes);
        Ok(IdentityChange::from_changed(replaced))
    }

    /// Trust only the key stored for this address or, before the first
    /// session, the contact's key from the server. Unknown is untrusted.
    async fn is_trusted_identity(
        &self,
        address: &ProtocolAddress,
        identity: &IdentityKey,
        _direction: Direction,
    ) -> Result<bool, SignalProtocolError> {
        self.expected.check("is_trusted_identity", address)?;
        let key_bytes = identity.serialize();
        let known = self.remote_identity.as_ref().or(self.expected_identity.as_ref());
        Ok(match known {
            None => false,
            Some(k) => k.as_slice() == key_bytes.as_ref(),
        })
    }

    async fn get_identity(
        &self,
        address: &ProtocolAddress,
    ) -> Result<Option<IdentityKey>, SignalProtocolError> {
        self.expected.check("get_identity", address)?;
        match &self.remote_identity {
            None => Ok(None),
            Some(b) => Ok(Some(IdentityKey::decode(b).map_err(corrupt("identity"))?)),
        }
    }
}

pub struct SessionPart {
    expected: Expected,
    session: Option<Vec<u8>>,
    updated: Option<Vec<u8>>,
}

#[async_trait(?Send)]
impl SessionStore for SessionPart {
    async fn load_session(
        &self,
        address: &ProtocolAddress,
    ) -> Result<Option<SessionRecord>, SignalProtocolError> {
        self.expected.check("load_session", address)?;
        match &self.session {
            None => Ok(None),
            Some(b) => Ok(Some(SessionRecord::deserialize(b).map_err(corrupt("session"))?)),
        }
    }

    async fn store_session(
        &mut self,
        address: &ProtocolAddress,
        record: &SessionRecord,
    ) -> Result<(), SignalProtocolError> {
        self.expected.check("store_session", address)?;
        let bytes = record.serialize()?;
        self.session = Some(bytes.clone());
        self.updated = Some(bytes);
        Ok(())
    }
}

pub struct PreKeyPart {
    entry: Option<(u32, Vec<u8>)>,
    removed: Option<u32>,
}

#[async_trait(?Send)]
impl PreKeyStore for PreKeyPart {
    async fn get_pre_key(&self, prekey_id: PreKeyId) -> Result<PreKeyRecord, SignalProtocolError> {
        let wanted: u32 = prekey_id.into();
        match &self.entry {
            Some((id, bytes)) if *id == wanted => PreKeyRecord::deserialize(bytes).map_err(corrupt("prekey")),
            _ => Err(SignalProtocolError::InvalidPreKeyId),
        }
    }

    async fn save_pre_key(
        &mut self,
        prekey_id: PreKeyId,
        record: &PreKeyRecord,
    ) -> Result<(), SignalProtocolError> {
        self.entry = Some((prekey_id.into(), record.serialize()?));
        Ok(())
    }

    async fn remove_pre_key(&mut self, prekey_id: PreKeyId) -> Result<(), SignalProtocolError> {
        let id: u32 = prekey_id.into();
        self.entry = None;
        self.removed = Some(id);
        Ok(())
    }
}

pub struct SignedPreKeyPart {
    entry: Option<(u32, Vec<u8>)>,
}

#[async_trait(?Send)]
impl SignedPreKeyStore for SignedPreKeyPart {
    async fn get_signed_pre_key(
        &self,
        signed_prekey_id: SignedPreKeyId,
    ) -> Result<SignedPreKeyRecord, SignalProtocolError> {
        let wanted: u32 = signed_prekey_id.into();
        match &self.entry {
            Some((id, bytes)) if *id == wanted => SignedPreKeyRecord::deserialize(bytes).map_err(corrupt("prekey")),
            _ => Err(SignalProtocolError::InvalidSignedPreKeyId),
        }
    }

    async fn save_signed_pre_key(
        &mut self,
        signed_prekey_id: SignedPreKeyId,
        record: &SignedPreKeyRecord,
    ) -> Result<(), SignalProtocolError> {
        self.entry = Some((signed_prekey_id.into(), record.serialize()?));
        Ok(())
    }
}

pub struct KyberPreKeyPart {
    entry: Option<(u32, Vec<u8>, bool)>,
    used_base_keys: Vec<Vec<u8>>,
    removed: Option<u32>,
    marked_last_resort: Option<(u32, u32, Vec<u8>)>,
}

#[async_trait(?Send)]
impl KyberPreKeyStore for KyberPreKeyPart {
    async fn get_kyber_pre_key(
        &self,
        kyber_prekey_id: KyberPreKeyId,
    ) -> Result<KyberPreKeyRecord, SignalProtocolError> {
        let wanted: u32 = kyber_prekey_id.into();
        match &self.entry {
            Some((id, bytes, _)) if *id == wanted => KyberPreKeyRecord::deserialize(bytes).map_err(corrupt("prekey")),
            _ => Err(SignalProtocolError::InvalidKyberPreKeyId),
        }
    }

    async fn save_kyber_pre_key(
        &mut self,
        kyber_prekey_id: KyberPreKeyId,
        record: &KyberPreKeyRecord,
    ) -> Result<(), SignalProtocolError> {
        self.entry = Some((kyber_prekey_id.into(), record.serialize()?, false));
        Ok(())
    }

    /// One-time Kyber prekeys are deleted. A last-resort Kyber prekey stays,
    /// but each (signed prekey, base key) pair may use it only once: a replay
    /// of the same PreKey message after its session is gone is rejected.
    async fn mark_kyber_pre_key_used(
        &mut self,
        kyber_prekey_id: KyberPreKeyId,
        ec_prekey_id: SignedPreKeyId,
        base_key: &PublicKey,
    ) -> Result<(), SignalProtocolError> {
        let id: u32 = kyber_prekey_id.into();
        let is_last_resort = self
            .entry
            .as_ref()
            .map(|(k, _, lr)| *k == id && *lr)
            .unwrap_or(false);
        if is_last_resort {
            let base_bytes = base_key.serialize().to_vec();
            if self.used_base_keys.iter().any(|b| b == &base_bytes) {
                return Err(SignalProtocolError::InvalidMessage(
                    CiphertextMessageType::PreKey,
                    "reused base key with last-resort Kyber prekey".to_owned(),
                ));
            }
            self.used_base_keys.push(base_bytes.clone());
            self.marked_last_resort = Some((id, ec_prekey_id.into(), base_bytes));
        } else {
            self.entry = None;
            self.removed = Some(id);
        }
        Ok(())
    }
}

pub struct SenderKeyPart {
    expected: Option<(ProtocolAddress, Uuid)>,
    record: Option<Vec<u8>>,
    updated: Option<Vec<u8>>,
}

impl SenderKeyPart {
    fn check(&self, sender: &ProtocolAddress, distribution_id: Uuid) -> Result<(), SignalProtocolError> {
        match &self.expected {
            Some((exp_sender, exp_dist)) if exp_sender == sender && *exp_dist == distribution_id => {
                Ok(())
            }
            _ => Err(mismatch(
                "sender_key",
                format!("sender key snapshot does not belong to {sender} / {distribution_id}"),
            )),
        }
    }
}

#[async_trait(?Send)]
impl SenderKeyStore for SenderKeyPart {
    async fn store_sender_key(
        &mut self,
        sender: &ProtocolAddress,
        distribution_id: Uuid,
        record: &SenderKeyRecord,
    ) -> Result<(), SignalProtocolError> {
        self.check(sender, distribution_id)?;
        let bytes = record.serialize()?;
        self.record = Some(bytes.clone());
        self.updated = Some(bytes);
        Ok(())
    }

    async fn load_sender_key(
        &mut self,
        sender: &ProtocolAddress,
        distribution_id: Uuid,
    ) -> Result<Option<SenderKeyRecord>, SignalProtocolError> {
        self.check(sender, distribution_id)?;
        match &self.record {
            None => Ok(None),
            Some(b) => Ok(Some(SenderKeyRecord::deserialize(b).map_err(corrupt("sender key"))?)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::error::SignalErrorKind;
    use futures::executor::block_on;
    use rand::rngs::OsRng;
    use rand::TryRngCore;

    fn snapshot(remote: Option<&str>) -> StoreSnapshot {
        let mut rng = OsRng.unwrap_err();
        StoreSnapshot {
            identity_key_pair: IdentityKeyPair::generate(&mut rng).serialize().to_vec(),
            registration_id: 1,
            remote_name: remote.map(str::to_owned),
            remote_device_id: 1,
            session: None,
            remote_identity: None,
            expected_identity: None,
            pre_key_id: None,
            pre_key_record: None,
            signed_pre_key_id: None,
            signed_pre_key_record: None,
            kyber_pre_key_id: None,
            kyber_pre_key_record: None,
            kyber_pre_key_is_last_resort: false,
            kyber_used_base_keys: vec![],
            sender_key: None,
        }
    }

    fn addr(name: &str) -> ProtocolAddress {
        ProtocolAddress::new(name.to_owned(), DeviceId::try_from(1u32).unwrap())
    }

    #[test]
    fn other_address_is_a_typed_mismatch() {
        let stores = TxStores::from_snapshot(snapshot(Some("a"))).unwrap();
        fn kind<T>(r: Result<T, SignalProtocolError>) -> Result<(), SignalErrorKind> {
            r.map(|_| ()).map_err(|e| SignalError::from(e).kind)
        }
        assert_eq!(kind(block_on(stores.session.load_session(&addr("b")))), Err(SignalErrorKind::AddressMismatch));
        assert_eq!(kind(block_on(stores.identity.get_identity(&addr("b")))), Err(SignalErrorKind::AddressMismatch));
        assert!(block_on(stores.session.load_session(&addr("a"))).unwrap().is_none());

        let none = TxStores::from_snapshot(snapshot(None)).unwrap();
        assert_eq!(kind(block_on(none.session.load_session(&addr("a")))), Err(SignalErrorKind::AddressMismatch));
    }

    #[test]
    fn corrupt_stored_session_is_internal_not_invalid_message() {
        let mut s = snapshot(Some("a"));
        s.session = Some(vec![1, 2, 3]);
        let stores = TxStores::from_snapshot(s).unwrap();
        let err = block_on(stores.session.load_session(&addr("a"))).map(|_| ()).unwrap_err();
        assert_eq!(SignalError::from(err).kind, SignalErrorKind::Internal);
    }

    #[test]
    fn unknown_identity_is_untrusted_and_contact_key_is_trusted() {
        let mut rng = OsRng.unwrap_err();
        let theirs = *IdentityKeyPair::generate(&mut rng).identity_key();
        let other = *IdentityKeyPair::generate(&mut rng).identity_key();

        let stores = TxStores::from_snapshot(snapshot(Some("a"))).unwrap();
        assert!(!block_on(stores.identity.is_trusted_identity(&addr("a"), &theirs, Direction::Receiving)).unwrap());

        let mut s = snapshot(Some("a"));
        s.expected_identity = Some(theirs.serialize().to_vec());
        let mut stores = TxStores::from_snapshot(s).unwrap();
        assert!(block_on(stores.identity.is_trusted_identity(&addr("a"), &theirs, Direction::Receiving)).unwrap());
        assert!(!block_on(stores.identity.is_trusted_identity(&addr("a"), &other, Direction::Receiving)).unwrap());
        // The contact key is not stored until libsignal saves it.
        assert!(block_on(stores.identity.get_identity(&addr("a"))).unwrap().is_none());
        block_on(stores.identity.save_identity(&addr("a"), &theirs)).unwrap();
        assert_eq!(stores.into_delta().remote_identity, Some(theirs.serialize().to_vec()));
    }
}
