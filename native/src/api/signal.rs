//! FFI surface of the crypto core (libsignal with PQXDH + SPQR).
//!
//! Every protocol operation takes a [`StoreSnapshot`] with the rows it needs
//! and returns the resulting [`StoreDelta`]; Dart commits the delta together
//! with its own rows in one SQLCipher transaction.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use flutter_rust_bridge::frb;
use futures::executor::block_on;
use libsignal_protocol::{
    create_sender_key_distribution_message, group_decrypt, Fingerprint, ScannableFingerprint, group_encrypt, kem,
    message_decrypt_prekey, message_decrypt_signal, message_encrypt, process_prekey_bundle,
    process_sender_key_distribution_message, CiphertextMessageType, DeviceId, GenericSignedPreKey,
    IdentityKey, IdentityKeyPair, KeyPair, KyberPreKeyId, KyberPreKeyRecord, PreKeyBundle,
    PreKeyId, PreKeyRecord, PreKeySignalMessage, ProtocolAddress, PublicKey,
    SenderKeyDistributionMessage, SessionRecord, SessionUsabilityRequirements, SignalMessage,
    SignalProtocolError, SignedPreKeyId, SignedPreKeyRecord, Timestamp,
};
use rand::rngs::OsRng;
use rand::{Rng, TryRngCore};
use uuid::Uuid;

pub use crate::error::{SignalError, SignalErrorKind};
pub use crate::store::{StoreDelta, StoreSnapshot};
use crate::store::TxStores;

/// Signal message types inside an envelope (first ciphertext byte).
const MESSAGE_TYPE_WHISPER: u8 = CiphertextMessageType::Whisper as u8;
const MESSAGE_TYPE_PREKEY: u8 = CiphertextMessageType::PreKey as u8;

#[derive(Debug, Clone)]
pub struct GeneratedIdentity {
    pub identity_key_pair: Vec<u8>,
    pub public_key: Vec<u8>,
    pub registration_id: u32,
}

#[derive(Debug, Clone)]
pub struct GeneratedPreKey {
    pub id: u32,
    pub record: Vec<u8>,
    pub public_key: Vec<u8>,
}

/// A signed prekey or a Kyber prekey: public key signed by the identity key.
#[derive(Debug, Clone)]
pub struct GeneratedSignedPreKey {
    pub id: u32,
    pub record: Vec<u8>,
    pub public_key: Vec<u8>,
    pub signature: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct PreKeyBundleInput {
    pub registration_id: u32,
    pub device_id: u32,
    pub pre_key_id: Option<u32>,
    pub pre_key_public: Option<Vec<u8>>,
    pub signed_pre_key_id: u32,
    pub signed_pre_key_public: Vec<u8>,
    pub signed_pre_key_signature: Vec<u8>,
    pub kyber_pre_key_id: u32,
    pub kyber_pre_key_public: Vec<u8>,
    pub kyber_pre_key_signature: Vec<u8>,
    pub identity_key: Vec<u8>,
}

/// What a PreKey message refers to, so Dart can preload exactly these rows.
#[derive(Debug, Clone)]
pub struct PreKeyMessageInfo {
    pub pre_key_id: Option<u32>,
    pub signed_pre_key_id: u32,
    pub kyber_pre_key_id: u32,
    /// The sender's identity key as claimed in the message.
    pub identity_key: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct EncryptResult {
    pub message_type: u8,
    pub ciphertext: Vec<u8>,
    pub delta: StoreDelta,
}

#[derive(Debug, Clone)]
pub struct DecryptResult {
    pub plaintext: Vec<u8>,
    pub delta: StoreDelta,
}

#[derive(Debug, Clone)]
pub struct DistributionResult {
    pub message: Vec<u8>,
    pub delta: StoreDelta,
}

#[derive(Debug, Clone)]
pub struct GroupEncryptResult {
    pub ciphertext: Vec<u8>,
    pub delta: StoreDelta,
}

fn make_addr(name: &str, device_id: u32) -> Result<ProtocolAddress, SignalError> {
    let dev = DeviceId::try_from(device_id)
        .map_err(|e| SignalError::invalid_message(format!("device id {device_id}: {e}")))?;
    Ok(ProtocolAddress::new(name.to_owned(), dev))
}

fn now_time(now_ms: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_millis(now_ms)
}

fn identity_pair(bytes: &[u8]) -> Result<IdentityKeyPair, SignalError> {
    Ok(IdentityKeyPair::try_from(bytes)?)
}

/// Stores whose session and identity belong to `remote`.
fn remote_stores(snapshot: StoreSnapshot, remote: &ProtocolAddress) -> Result<TxStores, SignalError> {
    let stores = TxStores::from_snapshot(snapshot)?;
    stores.require_remote(remote)?;
    Ok(stores)
}

// ------------------------------------------------------------------ keys

#[frb(sync)]
pub fn generate_identity() -> Result<GeneratedIdentity, SignalError> {
    let mut rng = OsRng.unwrap_err();
    let kp = IdentityKeyPair::generate(&mut rng);
    let reg_id: u32 = (rng.random::<u32>() & 0x3fff).max(1);
    Ok(GeneratedIdentity {
        identity_key_pair: kp.serialize().to_vec(),
        public_key: kp.identity_key().serialize().to_vec(),
        registration_id: reg_id,
    })
}

fn pre_key(id: u32) -> Result<GeneratedPreKey, SignalError> {
    let mut rng = OsRng.unwrap_err();
    let kp = KeyPair::generate(&mut rng);
    let rec = PreKeyRecord::new(PreKeyId::from(id), &kp);
    Ok(GeneratedPreKey {
        id,
        record: rec.serialize()?,
        public_key: kp.public_key.serialize().to_vec(),
    })
}

fn kyber_pre_key(ikp: &IdentityKeyPair, id: u32) -> Result<GeneratedSignedPreKey, SignalError> {
    let rec = KyberPreKeyRecord::generate(
        kem::KeyType::Kyber1024,
        KyberPreKeyId::from(id),
        ikp.private_key(),
    )?;
    Ok(GeneratedSignedPreKey {
        id,
        record: rec.serialize()?,
        public_key: rec.public_key()?.serialize().to_vec(),
        signature: rec.signature()?,
    })
}

#[frb(sync)]
pub fn generate_pre_key(id: u32) -> Result<GeneratedPreKey, SignalError> {
    pre_key(id)
}

/// One-time EC prekeys `start_id .. start_id + count` (runs off the UI thread).
pub fn generate_pre_keys(start_id: u32, count: u32) -> Result<Vec<GeneratedPreKey>, SignalError> {
    (0..count).map(|i| pre_key(start_id + i)).collect()
}

#[frb(sync)]
pub fn generate_signed_pre_key(
    identity_key_pair: Vec<u8>,
    id: u32,
    timestamp_ms: u64,
) -> Result<GeneratedSignedPreKey, SignalError> {
    let mut rng = OsRng.unwrap_err();
    let ikp = identity_pair(&identity_key_pair)?;
    let kp = KeyPair::generate(&mut rng);
    let sig = ikp
        .private_key()
        .calculate_signature(&kp.public_key.serialize(), &mut rng)
        .map_err(SignalProtocolError::from)?;
    let rec = SignedPreKeyRecord::new(
        SignedPreKeyId::from(id),
        Timestamp::from_epoch_millis(timestamp_ms),
        &kp,
        &sig,
    );
    Ok(GeneratedSignedPreKey {
        id,
        record: rec.serialize()?,
        public_key: kp.public_key.serialize().to_vec(),
        signature: sig.to_vec(),
    })
}

/// A Kyber-1024 prekey signed by the identity key (one-time or last-resort:
/// the record is the same, the store decides how it is used).
#[frb(sync)]
pub fn generate_kyber_pre_key(
    identity_key_pair: Vec<u8>,
    id: u32,
) -> Result<GeneratedSignedPreKey, SignalError> {
    kyber_pre_key(&identity_pair(&identity_key_pair)?, id)
}

/// Kyber-1024 prekeys `start_id .. start_id + count` (runs off the UI thread).
pub fn generate_kyber_pre_keys(
    identity_key_pair: Vec<u8>,
    start_id: u32,
    count: u32,
) -> Result<Vec<GeneratedSignedPreKey>, SignalError> {
    let ikp = identity_pair(&identity_key_pair)?;
    (0..count).map(|i| kyber_pre_key(&ikp, start_id + i)).collect()
}

// ------------------------------------------------------------------ 1:1

#[frb(sync)]
pub fn parse_pre_key_message(ciphertext: Vec<u8>) -> Result<PreKeyMessageInfo, SignalError> {
    let msg = PreKeySignalMessage::try_from(ciphertext.as_slice())?;
    let kyber_id: u32 = msg
        .kyber_pre_key_id()
        .ok_or_else(|| SignalError::invalid_message("PreKey message without a Kyber prekey (no PQXDH)"))?
        .into();
    Ok(PreKeyMessageInfo {
        pre_key_id: msg.pre_key_id().map(u32::from),
        signed_pre_key_id: msg.signed_pre_key_id().into(),
        kyber_pre_key_id: kyber_id,
        identity_key: msg.identity_key().serialize().to_vec(),
    })
}

#[frb(sync)]
pub fn process_pre_key_bundle_op(
    local_name: String,
    local_device_id: u32,
    remote_name: String,
    remote_device_id: u32,
    bundle: PreKeyBundleInput,
    now_ms: u64,
    snapshot: StoreSnapshot,
) -> Result<StoreDelta, SignalError> {
    let local_addr = make_addr(&local_name, local_device_id)?;
    let remote_addr = make_addr(&remote_name, remote_device_id)?;
    let mut stores = remote_stores(snapshot, &remote_addr)?;
    let pre_key = match (bundle.pre_key_id, bundle.pre_key_public) {
        (Some(id), Some(pub_bytes)) => Some((PreKeyId::from(id), PublicKey::deserialize(&pub_bytes).map_err(SignalProtocolError::from)?)),
        _ => None,
    };
    let spk_pub =
        PublicKey::deserialize(&bundle.signed_pre_key_public).map_err(SignalProtocolError::from)?;
    let kpk_pub = kem::PublicKey::deserialize(&bundle.kyber_pre_key_public)?;
    let ik = IdentityKey::decode(&bundle.identity_key)?;
    let dev = DeviceId::try_from(bundle.device_id)
        .map_err(|e| SignalError::invalid_message(format!("bundle device id: {e}")))?;
    let pkb = PreKeyBundle::new(
        bundle.registration_id,
        dev,
        pre_key,
        SignedPreKeyId::from(bundle.signed_pre_key_id),
        spk_pub,
        bundle.signed_pre_key_signature,
        KyberPreKeyId::from(bundle.kyber_pre_key_id),
        kpk_pub,
        bundle.kyber_pre_key_signature,
        ik,
    )?;

    let mut rng = OsRng.unwrap_err();
    block_on(process_prekey_bundle(
        &remote_addr,
        &local_addr,
        &mut stores.session,
        &mut stores.identity,
        &pkb,
        now_time(now_ms),
        &mut rng,
    ))?;
    Ok(stores.into_delta())
}

#[frb(sync)]
pub fn encrypt_direct(
    local_name: String,
    local_device_id: u32,
    remote_name: String,
    remote_device_id: u32,
    plaintext: Vec<u8>,
    now_ms: u64,
    snapshot: StoreSnapshot,
) -> Result<EncryptResult, SignalError> {
    let local_addr = make_addr(&local_name, local_device_id)?;
    let remote_addr = make_addr(&remote_name, remote_device_id)?;
    let mut stores = remote_stores(snapshot, &remote_addr)?;
    let mut rng = OsRng.unwrap_err();
    let ct = block_on(message_encrypt(
        &plaintext,
        &remote_addr,
        &local_addr,
        &mut stores.session,
        &mut stores.identity,
        now_time(now_ms),
        &mut rng,
    ))?;
    Ok(EncryptResult {
        message_type: ct.message_type() as u8,
        ciphertext: ct.serialize().to_vec(),
        delta: stores.into_delta(),
    })
}

#[frb(sync)]
pub fn decrypt_direct(
    local_name: String,
    local_device_id: u32,
    remote_name: String,
    remote_device_id: u32,
    message_type: u8,
    ciphertext: Vec<u8>,
    snapshot: StoreSnapshot,
) -> Result<DecryptResult, SignalError> {
    let local_addr = make_addr(&local_name, local_device_id)?;
    let remote_addr = make_addr(&remote_name, remote_device_id)?;
    let mut stores = remote_stores(snapshot, &remote_addr)?;
    let mut rng = OsRng.unwrap_err();
    let plaintext = match message_type {
        MESSAGE_TYPE_PREKEY => {
            let msg = PreKeySignalMessage::try_from(ciphertext.as_slice())?;
            block_on(message_decrypt_prekey(
                &msg,
                &remote_addr,
                &local_addr,
                &mut stores.session,
                &mut stores.identity,
                &mut stores.pre_key,
                &stores.signed_pre_key,
                &mut stores.kyber_pre_key,
                &mut rng,
            ))?
            .plaintext
        }
        MESSAGE_TYPE_WHISPER => {
            let msg = SignalMessage::try_from(ciphertext.as_slice())?;
            block_on(message_decrypt_signal(
                &msg,
                &remote_addr,
                &local_addr,
                &mut stores.session,
                &mut stores.identity,
                &mut rng,
            ))?
        }
        other => {
            return Err(SignalError::invalid_message(format!(
                "unsupported direct message type {other}"
            )))
        }
    };
    Ok(DecryptResult {
        plaintext,
        delta: stores.into_delta(),
    })
}

// ------------------------------------------------------------------ groups
// Sender keys for future group chats (Ф-11/Ф-12); not used by the app yet.

#[frb(sync)]
pub fn create_sender_key_distribution(
    sender_name: String,
    sender_device_id: u32,
    distribution_id: String,
    snapshot: StoreSnapshot,
) -> Result<DistributionResult, SignalError> {
    let sender_addr = make_addr(&sender_name, sender_device_id)?;
    let dist_id = parse_uuid(&distribution_id)?;
    let mut stores = TxStores::from_snapshot(snapshot)?.with_expected_sender_key(sender_addr.clone(), dist_id);
    let mut rng = OsRng.unwrap_err();
    let skdm = block_on(create_sender_key_distribution_message(
        &sender_addr,
        dist_id,
        &mut stores.sender_key,
        &mut rng,
    ))?;
    Ok(DistributionResult {
        message: skdm.serialized().to_vec(),
        delta: stores.into_delta(),
    })
}

#[frb(sync)]
pub fn process_sender_key_distribution(
    sender_name: String,
    sender_device_id: u32,
    distribution_id: String,
    message: Vec<u8>,
    snapshot: StoreSnapshot,
) -> Result<StoreDelta, SignalError> {
    let sender_addr = make_addr(&sender_name, sender_device_id)?;
    let dist_id = parse_uuid(&distribution_id)?;
    let skdm = SenderKeyDistributionMessage::try_from(message.as_slice())?;
    let mut stores = TxStores::from_snapshot(snapshot)?.with_expected_sender_key(sender_addr.clone(), dist_id);
    block_on(process_sender_key_distribution_message(
        &sender_addr,
        &skdm,
        &mut stores.sender_key,
    ))?;
    Ok(stores.into_delta())
}

#[frb(sync)]
pub fn encrypt_group(
    sender_name: String,
    sender_device_id: u32,
    distribution_id: String,
    plaintext: Vec<u8>,
    snapshot: StoreSnapshot,
) -> Result<GroupEncryptResult, SignalError> {
    let sender_addr = make_addr(&sender_name, sender_device_id)?;
    let dist_id = parse_uuid(&distribution_id)?;
    let mut stores = TxStores::from_snapshot(snapshot)?.with_expected_sender_key(sender_addr.clone(), dist_id);
    let mut rng = OsRng.unwrap_err();
    let skm = block_on(group_encrypt(
        &mut stores.sender_key,
        &sender_addr,
        dist_id,
        &plaintext,
        &mut rng,
    ))?;
    Ok(GroupEncryptResult {
        ciphertext: skm.serialized().to_vec(),
        delta: stores.into_delta(),
    })
}

#[frb(sync)]
pub fn decrypt_group(
    sender_name: String,
    sender_device_id: u32,
    distribution_id: String,
    ciphertext: Vec<u8>,
    snapshot: StoreSnapshot,
) -> Result<DecryptResult, SignalError> {
    let sender_addr = make_addr(&sender_name, sender_device_id)?;
    let dist_id = parse_uuid(&distribution_id)?;
    let mut stores = TxStores::from_snapshot(snapshot)?.with_expected_sender_key(sender_addr.clone(), dist_id);
    let plaintext = block_on(group_decrypt(&ciphertext, &mut stores.sender_key, &sender_addr))?;
    Ok(DecryptResult {
        plaintext,
        delta: stores.into_delta(),
    })
}

fn parse_uuid(s: &str) -> Result<Uuid, SignalError> {
    Uuid::parse_str(s).map_err(|e| SignalError::invalid_message(format!("distribution id: {e}")))
}

// ------------------------------------------------------------------ safety numbers

/// Safety-number format, as in Signal: version 2 of the scannable code,
/// 5200 SHA-512 iterations per side.
pub const FINGERPRINT_VERSION: u32 = 2;
pub const FINGERPRINT_ITERATIONS: u32 = 5200;

/// A safety number for one pair of identities.
#[derive(Debug, Clone)]
pub struct SafetyNumber {
    /// 60 digits (12 groups of 5 without separators); the same on both sides.
    pub digits: String,
    /// The scannable code (protobuf `CombinedFingerprints`) shown as a QR code.
    /// Each side's bytes list its own fingerprint first, so they differ between
    /// the two phones; [`compare_safety_number`] checks the other side's code.
    pub scannable: Vec<u8>,
}

/// The 16 bytes of a UUID user id, the stable identifier inside the code.
fn user_id_bytes(id: &str) -> Result<[u8; 16], SignalError> {
    Uuid::parse_str(id)
        .map(|u| *u.as_bytes())
        .map_err(|e| SignalError::new(SignalErrorKind::InvalidFingerprint, format!("user id: {e}")))
}

fn identity_key(bytes: &[u8], what: &str) -> Result<IdentityKey, SignalError> {
    IdentityKey::decode(bytes)
        .map_err(|e| SignalError::new(SignalErrorKind::InvalidFingerprint, format!("{what} identity key: {e}")))
}

/// The public identity key of a serialized identity key pair.
#[frb(sync)]
pub fn identity_public_key(identity_key_pair: Vec<u8>) -> Result<Vec<u8>, SignalError> {
    Ok(identity_pair(&identity_key_pair)?.identity_key().serialize().to_vec())
}

/// Computes the safety number between this account (`local_id`, a UUID user
/// id, and its device's public identity key) and a contact (`remote_id`,
/// `remote_identity_public`). Keys are serialized public identity keys.
#[frb(sync)]
pub fn safety_number(
    local_id: String,
    local_identity_public: Vec<u8>,
    remote_id: String,
    remote_identity_public: Vec<u8>,
) -> Result<SafetyNumber, SignalError> {
    let fp = Fingerprint::new(
        FINGERPRINT_VERSION,
        FINGERPRINT_ITERATIONS,
        &user_id_bytes(&local_id)?,
        &identity_key(&local_identity_public, "local")?,
        &user_id_bytes(&remote_id)?,
        &identity_key(&remote_identity_public, "remote")?,
    )?;
    Ok(SafetyNumber {
        digits: fp.display_string()?,
        scannable: fp.scannable.serialize()?,
    })
}

/// Compares a code scanned from the contact's screen (`scanned`) with this
/// side's scannable code (`ours`, from [`safety_number`]). True only if both
/// fingerprints match; another version is `FingerprintVersionMismatch`,
/// malformed bytes `InvalidFingerprint`.
#[frb(sync)]
pub fn compare_safety_number(ours: Vec<u8>, scanned: Vec<u8>) -> Result<bool, SignalError> {
    let ours = ScannableFingerprint::deserialize(&ours)?;
    Ok(ours.compare(&scanned)?)
}

// ------------------------------------------------------------------ inspection

/// True if the stored session has a usable sending chain with the PQ ratchet (SPQR).
#[frb(sync)]
pub fn has_spqr_ratchet(session_bytes: Vec<u8>) -> Result<bool, SignalError> {
    let rec = SessionRecord::deserialize(&session_bytes)?;
    Ok(rec.has_usable_sender_chain(SystemTime::now(), SessionUsabilityRequirements::Spqr)?)
}

#[cfg(test)]
mod safety_number_tests {
    use super::*;

    const ALICE: &str = "0190d9a4-1c2b-7e6f-8a9b-0c1d2e3f4a5b";
    const BOB: &str = "0190d9a4-1c2b-7e6f-8a9b-0c1d2e3f4a5c";

    fn key() -> Vec<u8> {
        generate_identity().unwrap().public_key
    }

    #[test]
    fn digits_are_symmetric_and_scans_match() {
        let (a, b) = (key(), key());
        let alice = safety_number(ALICE.into(), a.clone(), BOB.into(), b.clone()).unwrap();
        let bob = safety_number(BOB.into(), b, ALICE.into(), a).unwrap();
        assert_eq!(alice.digits.len(), 60);
        assert!(alice.digits.chars().all(|c| c.is_ascii_digit()));
        assert_eq!(alice.digits, bob.digits);
        assert!(compare_safety_number(alice.scannable.clone(), bob.scannable.clone()).unwrap());
        assert!(compare_safety_number(bob.scannable, alice.scannable).unwrap());
    }

    #[test]
    fn any_changed_key_or_id_changes_the_code() {
        let (a, b) = (key(), key());
        let base = safety_number(ALICE.into(), a.clone(), BOB.into(), b.clone()).unwrap();
        let other = "0190d9a4-1c2b-7e6f-8a9b-0c1d2e3f4a5d";
        let variants = [
            safety_number(ALICE.into(), key(), BOB.into(), b.clone()).unwrap(),
            safety_number(ALICE.into(), a.clone(), BOB.into(), key()).unwrap(),
            safety_number(other.into(), a.clone(), BOB.into(), b.clone()).unwrap(),
            safety_number(ALICE.into(), a.clone(), other.into(), b.clone()).unwrap(),
        ];
        for v in variants {
            assert_ne!(v.digits, base.digits);
            // The other side's code for the changed pair does not match ours.
            assert!(!compare_safety_number(base.scannable.clone(), v.scannable.clone()).unwrap());
        }
    }

    #[test]
    fn compare_reports_mismatch_version_and_format() {
        let (a, b, c) = (key(), key(), key());
        let alice = safety_number(ALICE.into(), a.clone(), BOB.into(), b.clone()).unwrap();
        // Bob's screen shows a key for Alice that is not hers (a swapped key).
        let mitm = safety_number(BOB.into(), b, ALICE.into(), c).unwrap();
        assert!(!compare_safety_number(alice.scannable.clone(), mitm.scannable).unwrap());
        // Our own code scanned back (e.g. a photo of this screen): no match.
        assert!(!compare_safety_number(alice.scannable.clone(), alice.scannable.clone()).unwrap());

        // Version 1 (an older format): typed error, no panic.
        let v1 = Fingerprint::new(1, FINGERPRINT_ITERATIONS, &user_id_bytes(BOB).unwrap(),
            &IdentityKey::decode(&key()).unwrap(), &user_id_bytes(ALICE).unwrap(),
            &IdentityKey::decode(&a).unwrap()).unwrap().scannable.serialize().unwrap();
        let e = compare_safety_number(alice.scannable.clone(), v1).unwrap_err();
        assert_eq!(e.kind, SignalErrorKind::FingerprintVersionMismatch);

        for junk in [vec![], vec![0xff, 0x01, 0x02], b"msgr:not-a-code".to_vec()] {
            let e = compare_safety_number(alice.scannable.clone(), junk).unwrap_err();
            assert!(
                matches!(e.kind, SignalErrorKind::InvalidFingerprint | SignalErrorKind::FingerprintVersionMismatch),
                "{e}"
            );
        }
        let e = safety_number("not-a-uuid".into(), a.clone(), BOB.into(), a.clone()).unwrap_err();
        assert_eq!(e.kind, SignalErrorKind::InvalidFingerprint);
        let e = safety_number(ALICE.into(), vec![1, 2, 3], BOB.into(), a).unwrap_err();
        assert_eq!(e.kind, SignalErrorKind::InvalidFingerprint);
    }

    #[test]
    fn public_key_of_pair() {
        let g = generate_identity().unwrap();
        assert_eq!(identity_public_key(g.identity_key_pair).unwrap(), g.public_key);
    }
}
