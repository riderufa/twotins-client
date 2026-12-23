//! Streaming file-to-file encryption, Padmé size padding, SHA-256 integrity
//! verification, and image metadata (EXIF/XMP/IPTC/comment) stripping for
//! E2EE attachments.
//!
//! Format (version 1):
//! - Header (28 bytes, also passed as AEAD AAD for every chunk):
//!   - `0..4`:  magic `b"MSGA"`
//!   - `4`:     format version `1`
//!   - `5..9`:  chunk size `u32` big-endian (`65536` = 64 KiB)
//!   - `9..28`: random 19-byte `nonce_prefix`
//! - Body: one or more XChaCha20-Poly1305 chunks (up to 64 KiB plaintext + 16 B tag each).
//!   - 24-byte nonce: `nonce_prefix (19 B) || chunk_index_be (4 B) || final_flag (1 B)`
//!   - `final_flag` is `0x00` for non-final chunks and `0x01` for the final chunk.
//! - Plaintext stream: `original_plaintext` followed by zero-byte Padmé padding up to
//!   `attachment_padded_size(original_plaintext.len())`.

use std::fs::{self, File};
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use chacha20poly1305::aead::{AeadInPlace, KeyInit};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use flutter_rust_bridge::frb;
use img_parts::png::Png;
use img_parts::webp::WebP;
use img_parts::ImageEXIF;
use rand::RngCore;
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

/// Maximum ciphertext size accepted by the server (100 MiB).
pub const MAX_ATTACHMENT_CIPHERTEXT_SIZE: u64 = 100 * 1024 * 1024;
/// Images larger than 30 MiB use streaming metadata stripping instead of
/// in-memory `img-parts` parsing to keep memory bounded.
const MAX_IN_MEMORY_METADATA_STRIP_SIZE: u64 = 30 * 1024 * 1024;
const MAX_STREAM_EXIF_PEEK: usize = 128 * 1024;

const HEADER_MAGIC: [u8; 4] = *b"MSGA";
const FORMAT_VERSION: u8 = 1;
const CHUNK_SIZE: usize = 65_536;
const NONCE_PREFIX_LEN: usize = 19;
const HEADER_LEN: usize = 4 + 1 + 4 + NONCE_PREFIX_LEN; // 28 bytes
const TAG_LEN: usize = 16;
const KEY_LEN: usize = 32;
const DIGEST_LEN: usize = 32;
const MIN_PADDED_SIZE: u64 = 512;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AttachmentErrorKind {
    /// Ciphertext size after padding exceeds the 100 MiB limit.
    TooLarge,
    /// Invalid header, unexpected size, trailing bytes, non-zero padding, or
    /// malformed image when stripping metadata.
    InvalidFormat,
    /// SHA-256 digest of the ciphertext does not match the descriptor.
    DigestMismatch,
    /// AEAD authentication failed (wrong key, tampered/reordered/truncated chunk).
    AuthenticationFailed,
    /// Key or digest length is not 32 bytes.
    InvalidKey,
    /// Not enough free space on the filesystem (ENOSPC / EDQUOT).
    DiskFull,
    /// Path or filename exceeds the filesystem limit (ENAMETOOLONG).
    NameTooLong,
    /// Other filesystem I/O error (e.g. missing file, permission denied).
    Io,
}

#[derive(Debug, Clone)]
pub struct AttachmentError {
    pub kind: AttachmentErrorKind,
    pub message: String,
}

impl AttachmentError {
    fn new(kind: AttachmentErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
        }
    }

    fn io(e: io::Error) -> Self {
        let kind = match e.raw_os_error() {
            // ENOSPC is 28 on Linux/Android/macOS/iOS; EDQUOT is 69 (macOS/iOS) or 122 (Linux/Android).
            Some(28) => AttachmentErrorKind::DiskFull,
            #[cfg(any(target_os = "macos", target_os = "ios"))]
            Some(69) => AttachmentErrorKind::DiskFull,
            #[cfg(not(any(target_os = "macos", target_os = "ios")))]
            Some(122) => AttachmentErrorKind::DiskFull,
            // ENAMETOOLONG is 63 on macOS/iOS and 36 on Linux/Android.
            #[cfg(any(target_os = "macos", target_os = "ios"))]
            Some(63) => AttachmentErrorKind::NameTooLong,
            #[cfg(not(any(target_os = "macos", target_os = "ios")))]
            Some(36) => AttachmentErrorKind::NameTooLong,
            _ => match e.kind() {
                io::ErrorKind::StorageFull => AttachmentErrorKind::DiskFull,
                io::ErrorKind::InvalidFilename => AttachmentErrorKind::NameTooLong,
                _ => AttachmentErrorKind::Io,
            },
        };
        Self::new(kind, e.to_string())
    }
}

impl std::fmt::Display for AttachmentError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?}: {}", self.kind, self.message)
    }
}

impl std::error::Error for AttachmentError {}

#[derive(Debug, Clone)]
pub struct EncryptedAttachmentInfo {
    /// Random 32-byte per-attachment key.
    pub key: Vec<u8>,
    /// SHA-256 digest (32 bytes) of the complete ciphertext file.
    pub digest: Vec<u8>,
    /// Actual plaintext size in bytes (after metadata stripping if enabled).
    pub plaintext_size: u64,
    /// Padded plaintext size in bytes (Padmé bucket).
    pub padded_size: u64,
    /// Exact ciphertext file size in bytes.
    pub ciphertext_size: u64,
}

/// Computes the Padmé padded plaintext size (minimum 512 bytes) so the server
/// does not learn the exact file size.
#[frb(sync)]
pub fn attachment_padded_size(plaintext_size: u64) -> u64 {
    if plaintext_size <= MIN_PADDED_SIZE {
        return MIN_PADDED_SIZE;
    }
    let e = 63 - plaintext_size.leading_zeros();
    let s = 32 - e.leading_zeros();
    let z = e - s;
    let mask = (1u64 << z) - 1;
    plaintext_size
        .checked_add(mask)
        .map(|v| v & !mask)
        .unwrap_or(u64::MAX)
}

/// Computes the exact ciphertext file size (header + padded plaintext + per-chunk tags)
/// for a given plaintext size.
#[frb(sync)]
pub fn attachment_expected_ciphertext_size(plaintext_size: u64) -> u64 {
    let padded = attachment_padded_size(plaintext_size);
    let chunks = padded.div_ceil(CHUNK_SIZE as u64);
    (HEADER_LEN as u64)
        .saturating_add(padded)
        .saturating_add(chunks.saturating_mul(TAG_LEN as u64))
}

/// Maximum ciphertext size allowed by the protocol/server (100 MiB).
#[frb(sync)]
pub fn attachment_max_ciphertext_size() -> u64 {
    MAX_ATTACHMENT_CIPHERTEXT_SIZE
}

/// Encrypts `input_path` to `output_path` using streaming XChaCha20-Poly1305
/// with 64 KiB chunks and Padmé padding. When `strip_image_metadata` is true,
/// strips EXIF/GPS/XMP/IPTC/comment metadata from JPEG, PNG, and WebP images
/// before encryption while preserving the EXIF Orientation tag. Any temporary
/// stripped plaintext file is placed inside `temp_dir` (never next to
/// `output_path`) and deleted before returning.
pub fn encrypt_attachment_file(
    input_path: String,
    output_path: String,
    strip_image_metadata: bool,
    temp_dir: Option<String>,
) -> Result<EncryptedAttachmentInfo, AttachmentError> {
    let in_path = PathBuf::from(&input_path);
    let out_path = PathBuf::from(&output_path);

    let orig_meta = fs::metadata(&in_path).map_err(AttachmentError::io)?;
    if orig_meta.len() > MAX_ATTACHMENT_CIPHERTEXT_SIZE {
        return Err(AttachmentError::new(
            AttachmentErrorKind::TooLarge,
            "file exceeds maximum attachment size",
        ));
    }

    // Optional metadata stripping into a temporary file inside `temp_dir`
    // (never next to the ciphertext), deleted on drop.
    let mut temp_stripped: Option<CleanupGuard> = None;
    let source_path = if strip_image_metadata {
        let scratch_dir = temp_dir
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        match maybe_strip_image_metadata(&in_path, &scratch_dir, orig_meta.len())? {
            Some(stripped_path) => {
                temp_stripped = Some(CleanupGuard::new(stripped_path.clone()));
                stripped_path
            }
            None => in_path,
        }
    } else {
        in_path
    };

    let plaintext_size = fs::metadata(&source_path)
        .map_err(AttachmentError::io)?
        .len();
    let padded_size = attachment_padded_size(plaintext_size);
    let expected_ct_size = attachment_expected_ciphertext_size(plaintext_size);
    if expected_ct_size > MAX_ATTACHMENT_CIPHERTEXT_SIZE {
        return Err(AttachmentError::new(
            AttachmentErrorKind::TooLarge,
            format!(
                "padded ciphertext size {expected_ct_size} exceeds limit {MAX_ATTACHMENT_CIPHERTEXT_SIZE}"
            ),
        ));
    }

    let mut key = Zeroizing::new([0u8; KEY_LEN]);
    let mut nonce_prefix = [0u8; NONCE_PREFIX_LEN];
    let mut rng = rand::rng();
    rng.fill_bytes(key.as_mut());
    rng.fill_bytes(&mut nonce_prefix);

    let header = build_header(&nonce_prefix);
    let cipher = XChaCha20Poly1305::new(key.as_ref().into());

    let mut reader = BufReader::with_capacity(CHUNK_SIZE, File::open(&source_path).map_err(AttachmentError::io)?);
    let mut out_guard = CleanupGuard::new(out_path.clone());
    let out_file = File::create(&out_path).map_err(AttachmentError::io)?;
    let mut writer = BufWriter::with_capacity(CHUNK_SIZE + TAG_LEN, out_file);
    let mut hasher = Sha256::new();

    writer.write_all(&header).map_err(AttachmentError::io)?;
    hasher.update(header);

    let mut remaining_plain = plaintext_size;
    let mut remaining_pad = padded_size - plaintext_size;
    let mut chunk_index: u32 = 0;
    let mut buf = Vec::with_capacity(CHUNK_SIZE + TAG_LEN);
    let mut total_written: u64 = HEADER_LEN as u64;

    while remaining_plain + remaining_pad > 0 {
        let chunk_len = (remaining_plain + remaining_pad).min(CHUNK_SIZE as u64) as usize;
        let plain_take = remaining_plain.min(chunk_len as u64) as usize;

        buf.clear();
        buf.resize(chunk_len, 0u8);
        if plain_take > 0 {
            reader
                .read_exact(&mut buf[..plain_take])
                .map_err(AttachmentError::io)?;
            remaining_plain -= plain_take as u64;
        }
        remaining_pad -= (chunk_len - plain_take) as u64;

        let is_final = remaining_plain + remaining_pad == 0;
        let nonce = make_nonce(&nonce_prefix, chunk_index, is_final);
        let tag = cipher
            .encrypt_in_place_detached(&nonce, &header, &mut buf)
            .map_err(|_| {
                AttachmentError::new(
                    AttachmentErrorKind::AuthenticationFailed,
                    "AEAD encryption failed",
                )
            })?;
        buf.extend_from_slice(tag.as_slice());

        writer.write_all(&buf).map_err(AttachmentError::io)?;
        hasher.update(&buf);
        total_written += buf.len() as u64;

        chunk_index = chunk_index.checked_add(1).ok_or_else(|| {
            AttachmentError::new(AttachmentErrorKind::TooLarge, "chunk counter overflow")
        })?;
    }

    // Ensure the input file did not grow concurrently while reading.
    let mut extra = [0u8; 1];
    if reader.read(&mut extra).map_err(AttachmentError::io)? != 0 {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            "input file changed during encryption",
        ));
    }

    writer.flush().map_err(AttachmentError::io)?;
    let out_file = writer.into_inner().map_err(|e| AttachmentError::io(e.into_error()))?;
    out_file.sync_all().map_err(AttachmentError::io)?;

    if total_written != expected_ct_size {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            "ciphertext size mismatch",
        ));
    }

    out_guard.disarm();
    drop(temp_stripped);

    let digest = hasher.finalize().to_vec();
    Ok(EncryptedAttachmentInfo {
        key: key.to_vec(),
        digest,
        plaintext_size,
        padded_size,
        ciphertext_size: total_written,
    })
}

/// Verifies an encrypted attachment file (size, SHA-256 digest, header, AEAD of
/// every chunk, final chunk flag, and zero padding) without writing plaintext to disk.
pub fn verify_attachment_file(
    input_path: String,
    key: Vec<u8>,
    expected_digest: Vec<u8>,
    expected_plaintext_size: u64,
) -> Result<(), AttachmentError> {
    let key = Zeroizing::new(key);
    let mut sink = io::sink();
    decrypt_streaming(
        Path::new(&input_path),
        &mut sink,
        &key,
        &expected_digest,
        expected_plaintext_size,
    )
}

/// Verifies and decrypts `input_path` to `output_path`. Checks size and SHA-256
/// digest before decrypting any chunk, and deletes `output_path` on any error so
/// partial plaintext is never left on disk.
pub fn decrypt_attachment_file(
    input_path: String,
    output_path: String,
    key: Vec<u8>,
    expected_digest: Vec<u8>,
    expected_plaintext_size: u64,
) -> Result<(), AttachmentError> {
    let key = Zeroizing::new(key);
    let out_path = PathBuf::from(&output_path);
    let mut out_guard = CleanupGuard::new(out_path.clone());
    // Pre-check parameters and digest before even creating output_path.
    let mut in_file = prepare_and_verify_digest(
        Path::new(&input_path),
        &key,
        &expected_digest,
        expected_plaintext_size,
    )?;
    let out_file = File::create(&out_path).map_err(AttachmentError::io)?;
    let mut writer = BufWriter::with_capacity(CHUNK_SIZE, out_file);
    decrypt_verified_stream(&mut in_file, &mut writer, &key, expected_plaintext_size)?;
    writer.flush().map_err(AttachmentError::io)?;
    out_guard.disarm();
    Ok(())
}

fn decrypt_streaming<W: Write>(
    input_path: &Path,
    writer: &mut W,
    key: &[u8],
    expected_digest: &[u8],
    expected_plaintext_size: u64,
) -> Result<(), AttachmentError> {
    let mut in_file =
        prepare_and_verify_digest(input_path, key, expected_digest, expected_plaintext_size)?;
    decrypt_verified_stream(&mut in_file, writer, key, expected_plaintext_size)
}

fn prepare_and_verify_digest(
    input_path: &Path,
    key: &[u8],
    expected_digest: &[u8],
    expected_plaintext_size: u64,
) -> Result<File, AttachmentError> {
    if key.len() != KEY_LEN {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidKey,
            format!("key must be {KEY_LEN} bytes"),
        ));
    }
    if expected_digest.len() != DIGEST_LEN {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidKey,
            format!("digest must be {DIGEST_LEN} bytes"),
        ));
    }
    let padded_size = attachment_padded_size(expected_plaintext_size);
    if expected_plaintext_size > padded_size {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            "plaintext size exceeds padded size",
        ));
    }
    let expected_ct_size = attachment_expected_ciphertext_size(expected_plaintext_size);
    if expected_ct_size > MAX_ATTACHMENT_CIPHERTEXT_SIZE {
        return Err(AttachmentError::new(
            AttachmentErrorKind::TooLarge,
            "expected ciphertext size exceeds limit",
        ));
    }

    let mut file = File::open(input_path).map_err(AttachmentError::io)?;
    let actual_size = file.metadata().map_err(AttachmentError::io)?.len();
    if actual_size != expected_ct_size {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            format!("ciphertext size {actual_size} does not match expected {expected_ct_size}"),
        ));
    }

    // Pass 1: verify SHA-256 digest of the complete ciphertext BEFORE decrypting.
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; CHUNK_SIZE];
    loop {
        let n = file.read(&mut buf).map_err(AttachmentError::io)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let actual_digest = hasher.finalize();
    if actual_digest.as_slice().ct_eq(expected_digest).unwrap_u8() != 1 {
        return Err(AttachmentError::new(
            AttachmentErrorKind::DigestMismatch,
            "ciphertext SHA-256 digest mismatch",
        ));
    }

    file.seek(SeekFrom::Start(0)).map_err(AttachmentError::io)?;
    Ok(file)
}

fn decrypt_verified_stream<W: Write>(
    file: &mut File,
    writer: &mut W,
    key: &[u8],
    expected_plaintext_size: u64,
) -> Result<(), AttachmentError> {
    let padded_size = attachment_padded_size(expected_plaintext_size);
    let total_chunks = padded_size.div_ceil(CHUNK_SIZE as u64);

    let mut reader = BufReader::with_capacity(CHUNK_SIZE + TAG_LEN, file);
    let mut header = [0u8; HEADER_LEN];
    reader.read_exact(&mut header).map_err(|_| {
        AttachmentError::new(AttachmentErrorKind::InvalidFormat, "truncated header")
    })?;
    if header[0..4] != HEADER_MAGIC {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            "invalid attachment magic",
        ));
    }
    if header[4] != FORMAT_VERSION {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            format!("unsupported format version {}", header[4]),
        ));
    }
    let chunk_size = u32::from_be_bytes([header[5], header[6], header[7], header[8]]) as usize;
    if chunk_size != CHUNK_SIZE {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            format!("unsupported chunk size {chunk_size}"),
        ));
    }
    let mut nonce_prefix = [0u8; NONCE_PREFIX_LEN];
    nonce_prefix.copy_from_slice(&header[9..HEADER_LEN]);

    let key_arr = Zeroizing::new({
        let mut k = [0u8; KEY_LEN];
        k.copy_from_slice(key);
        k
    });
    let cipher = XChaCha20Poly1305::new(key_arr.as_ref().into());

    let mut buf = Vec::with_capacity(CHUNK_SIZE + TAG_LEN);
    let mut plain_written = 0u64;

    for chunk_index in 0..total_chunks {
        let is_final = chunk_index + 1 == total_chunks;
        let expected_chunk_plain = if is_final {
            (padded_size - chunk_index * (CHUNK_SIZE as u64)) as usize
        } else {
            CHUNK_SIZE
        };
        let chunk_ct_len = expected_chunk_plain + TAG_LEN;
        buf.clear();
        buf.resize(chunk_ct_len, 0u8);
        reader.read_exact(&mut buf).map_err(|_| {
            AttachmentError::new(AttachmentErrorKind::InvalidFormat, "truncated ciphertext chunk")
        })?;

        let tag_start = expected_chunk_plain;
        let tag = chacha20poly1305::Tag::clone_from_slice(&buf[tag_start..]);
        buf.truncate(tag_start);

        let nonce = make_nonce(&nonce_prefix, chunk_index as u32, is_final);
        cipher
            .decrypt_in_place_detached(&nonce, &header, &mut buf, &tag)
            .map_err(|_| {
                AttachmentError::new(
                    AttachmentErrorKind::AuthenticationFailed,
                    "AEAD decryption failed",
                )
            })?;

        let take = (expected_plaintext_size - plain_written).min(buf.len() as u64) as usize;
        if take > 0 {
            writer.write_all(&buf[..take]).map_err(AttachmentError::io)?;
            plain_written += take as u64;
        }
        // Verify trailing Padmé padding bytes are all zero.
        if buf[take..].iter().any(|&b| b != 0) {
            return Err(AttachmentError::new(
                AttachmentErrorKind::InvalidFormat,
                "non-zero padding byte",
            ));
        }
    }

    // Reject any trailing bytes after the final chunk.
    let mut extra = [0u8; 1];
    if reader.read(&mut extra).map_err(AttachmentError::io)? != 0 {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            "trailing bytes after final chunk",
        ));
    }
    if plain_written != expected_plaintext_size {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            "plaintext size mismatch",
        ));
    }
    Ok(())
}

fn build_header(nonce_prefix: &[u8; NONCE_PREFIX_LEN]) -> [u8; HEADER_LEN] {
    let mut header = [0u8; HEADER_LEN];
    header[0..4].copy_from_slice(&HEADER_MAGIC);
    header[4] = FORMAT_VERSION;
    header[5..9].copy_from_slice(&(CHUNK_SIZE as u32).to_be_bytes());
    header[9..HEADER_LEN].copy_from_slice(nonce_prefix);
    header
}

fn make_nonce(nonce_prefix: &[u8; NONCE_PREFIX_LEN], chunk_index: u32, is_final: bool) -> XNonce {
    let mut nonce = [0u8; 24];
    nonce[0..NONCE_PREFIX_LEN].copy_from_slice(nonce_prefix);
    nonce[19..23].copy_from_slice(&chunk_index.to_be_bytes());
    nonce[23] = if is_final { 1 } else { 0 };
    XNonce::from(nonce)
}

/// Strips EXIF, XMP, IPTC, comments, and text metadata from JPEG, PNG, and WebP
/// images into a temporary file inside `scratch_dir`, preserving only the EXIF
/// `Orientation` tag (0x0112) so camera photos stay upright.
///
/// Images larger than [`MAX_IN_MEMORY_METADATA_STRIP_SIZE`] (30 MiB) use
/// streaming segment/chunk filtering (JPEG, PNG) to keep memory bounded; large
/// WebP images (> 30 MiB) are rejected rather than loaded into RAM.
/// Returns `Ok(None)` for non-matching formats.
fn maybe_strip_image_metadata(
    input_path: &Path,
    scratch_dir: &Path,
    file_size: u64,
) -> Result<Option<PathBuf>, AttachmentError> {
    let mut f = File::open(input_path).map_err(AttachmentError::io)?;
    let mut magic = [0u8; 12];
    let n = f.read(&mut magic).map_err(AttachmentError::io)?;
    if n < 2 {
        return Ok(None);
    }

    let is_jpeg = magic[0] == 0xFF && magic[1] == 0xD8;
    let is_png = n >= 8 && magic[0..8] == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    let is_webp = n >= 12 && &magic[0..4] == b"RIFF" && &magic[8..12] == b"WEBP";

    if !is_jpeg && !is_png && !is_webp {
        return Ok(None);
    }

    fs::create_dir_all(scratch_dir).map_err(AttachmentError::io)?;
    let stripped_path = temp_scratch_path(scratch_dir);
    let mut guard = CleanupGuard::new(stripped_path.clone());
    let mut out = BufWriter::with_capacity(
        CHUNK_SIZE,
        File::create(&stripped_path).map_err(AttachmentError::io)?,
    );

    if is_jpeg {
        // Stream all JPEGs of any size in O(64 KiB) RAM while preserving EXIF Orientation.
        stream_strip_jpeg(input_path, &mut out)?;
        out.flush().map_err(AttachmentError::io)?;
        guard.disarm();
        return Ok(Some(stripped_path));
    }

    if file_size > MAX_IN_MEMORY_METADATA_STRIP_SIZE {
        if is_png {
            stream_strip_png(input_path, &mut out)?;
        } else {
            return Err(AttachmentError::new(
                AttachmentErrorKind::TooLarge,
                "WebP image exceeds 30 MiB metadata stripping limit",
            ));
        }
        out.flush().map_err(AttachmentError::io)?;
        guard.disarm();
        return Ok(Some(stripped_path));
    }

    let bytes = fs::read(input_path).map_err(AttachmentError::io)?;

    if is_png {
        let mut png = Png::from_bytes(bytes.into()).map_err(|e| {
            AttachmentError::new(
                AttachmentErrorKind::InvalidFormat,
                format!("invalid PNG: {e}"),
            )
        })?;
        let orientation = png
            .exif()
            .and_then(|e| extract_exif_orientation(e.as_ref()));
        png.set_exif(None);
        // Remove EXIF, text, and timestamp metadata chunks.
        png.chunks_mut().retain(|chunk| {
            !matches!(
                &chunk.kind(),
                b"eXIf" | b"tEXt" | b"iTXt" | b"zTXt" | b"tIME"
            )
        });
        if let Some(orient) = orientation {
            png.set_exif(Some(build_minimal_orientation_exif(orient).into()));
        }
        png.encoder()
            .write_to(&mut out)
            .map_err(AttachmentError::io)?;
    } else if is_webp {
        let mut webp = WebP::from_bytes(bytes.into()).map_err(|e| {
            AttachmentError::new(
                AttachmentErrorKind::InvalidFormat,
                format!("invalid WebP: {e}"),
            )
        })?;
        let orientation = webp
            .exif()
            .and_then(|e| extract_exif_orientation(e.as_ref()));
        webp.set_exif(None);
        let had_xmp = webp.chunks().iter().any(|c| c.id() == *b"XMP ");
        webp.chunks_mut()
            .retain(|chunk| !matches!(&chunk.id(), b"EXIF" | b"XMP "));
        if let Some(orient) = orientation {
            webp.set_exif(Some(build_minimal_orientation_exif(orient).into()));
        }
        let mut encoded = Vec::new();
        webp.encoder()
            .write_to(&mut encoded)
            .map_err(AttachmentError::io)?;
        if had_xmp && encoded.len() > 20 && &encoded[12..16] == b"VP8X" {
            // Clear the XMP flag bit (0x04) in the VP8X header chunk.
            encoded[20] &= !0x04;
        }
        out.write_all(&encoded).map_err(AttachmentError::io)?;
    }

    out.flush().map_err(AttachmentError::io)?;
    guard.disarm();
    Ok(Some(stripped_path))
}

/// Streams a JPEG file, dropping APP1 (EXIF/XMP), APP3..APP13, APP15, and COM
/// segments while preserving only the EXIF Orientation tag (if found).
fn stream_strip_jpeg<W: Write>(input_path: &Path, out: &mut W) -> Result<(), AttachmentError> {
    let mut reader = BufReader::with_capacity(
        CHUNK_SIZE,
        File::open(input_path).map_err(AttachmentError::io)?,
    );
    let mut soi = [0u8; 2];
    reader.read_exact(&mut soi).map_err(|_| {
        AttachmentError::new(AttachmentErrorKind::InvalidFormat, "truncated JPEG SOI")
    })?;
    if soi != [0xFF, 0xD8] {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            "invalid JPEG SOI",
        ));
    }
    out.write_all(&soi).map_err(AttachmentError::io)?;

    let mut emitted_orientation = false;
    let mut b = [0u8; 1];

    loop {
        // Find next 0xFF marker prefix.
        loop {
            if reader.read(&mut b).map_err(AttachmentError::io)? == 0 {
                return Ok(());
            }
            if b[0] == 0xFF {
                break;
            }
        }
        // Skip fill 0xFF bytes.
        let m = loop {
            if reader.read(&mut b).map_err(AttachmentError::io)? == 0 {
                return Ok(());
            }
            if b[0] != 0xFF {
                break b[0];
            }
        };

        // SOS (0xDA): stream remaining scan data directly.
        if m == 0xDA {
            out.write_all(&[0xFF, 0xDA]).map_err(AttachmentError::io)?;
            io::copy(&mut reader, out).map_err(AttachmentError::io)?;
            return Ok(());
        }

        // Standalone markers without length (RST0..RST7, EOI, TEM).
        if m == 0xD9 || m == 0x01 || (0xD0..=0xD7).contains(&m) {
            out.write_all(&[0xFF, m]).map_err(AttachmentError::io)?;
            if m == 0xD9 {
                return Ok(());
            }
            continue;
        }

        let mut len_bytes = [0u8; 2];
        reader.read_exact(&mut len_bytes).map_err(|_| {
            AttachmentError::new(AttachmentErrorKind::InvalidFormat, "truncated JPEG length")
        })?;
        let seg_len = u16::from_be_bytes(len_bytes) as usize;
        if seg_len < 2 {
            return Err(AttachmentError::new(
                AttachmentErrorKind::InvalidFormat,
                "invalid JPEG segment length",
            ));
        }
        let payload_len = seg_len - 2;
        let drop_seg = m == 0xE1 || m == 0xFE || (0xE3..=0xED).contains(&m) || m == 0xEF;

        if drop_seg {
            if m == 0xE1 && !emitted_orientation && payload_len <= MAX_STREAM_EXIF_PEEK {
                let mut payload = vec![0u8; payload_len];
                reader.read_exact(&mut payload).map_err(|_| {
                    AttachmentError::new(
                        AttachmentErrorKind::InvalidFormat,
                        "truncated JPEG APP1",
                    )
                })?;
                if payload.starts_with(b"Exif\0\0") {
                    if let Some(orient) = extract_exif_orientation(&payload[6..]) {
                        // Emit minimal Orientation APP1 right at the original APP1
                        // position (immediately after SOI/APP0 per Exif 2.3 §4.7.2).
                        let tiff = build_minimal_orientation_exif(orient);
                        let minimal_len = (2 + 6 + tiff.len()) as u16;
                        out.write_all(&[0xFF, 0xE1]).map_err(AttachmentError::io)?;
                        out.write_all(&minimal_len.to_be_bytes())
                            .map_err(AttachmentError::io)?;
                        out.write_all(b"Exif\0\0").map_err(AttachmentError::io)?;
                        out.write_all(&tiff).map_err(AttachmentError::io)?;
                        emitted_orientation = true;
                    }
                }
            } else {
                let mut limited = reader.by_ref().take(payload_len as u64);
                let skipped = io::copy(&mut limited, &mut io::sink()).map_err(AttachmentError::io)?;
                if skipped != payload_len as u64 {
                    return Err(AttachmentError::new(
                        AttachmentErrorKind::InvalidFormat,
                        "truncated JPEG segment",
                    ));
                }
            }
        } else {
            out.write_all(&[0xFF, m]).map_err(AttachmentError::io)?;
            out.write_all(&len_bytes).map_err(AttachmentError::io)?;
            let mut limited = reader.by_ref().take(payload_len as u64);
            let copied = io::copy(&mut limited, out).map_err(AttachmentError::io)?;
            if copied != payload_len as u64 {
                return Err(AttachmentError::new(
                    AttachmentErrorKind::InvalidFormat,
                    "truncated JPEG segment",
                ));
            }
        }
    }
}

/// Streams a PNG file, dropping `eXIf`, `tEXt`, `iTXt`, `zTXt`, and `tIME`
/// metadata chunks in O(64 KiB) memory.
fn stream_strip_png<W: Write>(input_path: &Path, out: &mut W) -> Result<(), AttachmentError> {
    let mut reader = BufReader::with_capacity(
        CHUNK_SIZE,
        File::open(input_path).map_err(AttachmentError::io)?,
    );
    let mut sig = [0u8; 8];
    reader.read_exact(&mut sig).map_err(|_| {
        AttachmentError::new(AttachmentErrorKind::InvalidFormat, "truncated PNG signature")
    })?;
    if sig != [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
        return Err(AttachmentError::new(
            AttachmentErrorKind::InvalidFormat,
            "invalid PNG signature",
        ));
    }
    out.write_all(&sig).map_err(AttachmentError::io)?;

    let mut hdr = [0u8; 8];
    loop {
        let n = reader.read(&mut hdr[..1]).map_err(AttachmentError::io)?;
        if n == 0 {
            return Ok(());
        }
        reader.read_exact(&mut hdr[1..]).map_err(|_| {
            AttachmentError::new(AttachmentErrorKind::InvalidFormat, "truncated PNG chunk header")
        })?;
        let chunk_len = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as u64;
        let kind = [hdr[4], hdr[5], hdr[6], hdr[7]];
        let drop_chunk = matches!(&kind, b"eXIf" | b"tEXt" | b"iTXt" | b"zTXt" | b"tIME");
        let total = chunk_len + 4; // data + CRC32
        if drop_chunk {
            let mut limited = reader.by_ref().take(total);
            let skipped = io::copy(&mut limited, &mut io::sink()).map_err(AttachmentError::io)?;
            if skipped != total {
                return Err(AttachmentError::new(
                    AttachmentErrorKind::InvalidFormat,
                    "truncated PNG chunk",
                ));
            }
        } else {
            out.write_all(&hdr).map_err(AttachmentError::io)?;
            let mut limited = reader.by_ref().take(total);
            let copied = io::copy(&mut limited, out).map_err(AttachmentError::io)?;
            if copied != total {
                return Err(AttachmentError::new(
                    AttachmentErrorKind::InvalidFormat,
                    "truncated PNG chunk",
                ));
            }
        }
        if &kind == b"IEND" {
            return Ok(());
        }
    }
}

/// Extracts EXIF tag `0x0112` (Orientation, valid values 1..=8) from raw TIFF
/// EXIF bytes (with or without leading `Exif\0\0`).
fn extract_exif_orientation(exif: &[u8]) -> Option<u16> {
    let tiff = exif.strip_prefix(b"Exif\0\0").unwrap_or(exif);
    if tiff.len() < 8 {
        return None;
    }
    let le = match &tiff[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return None,
    };
    let read_u16 = |off: usize| -> Option<u16> {
        let end = off.checked_add(2)?;
        let b = tiff.get(off..end)?;
        Some(if le {
            u16::from_le_bytes([b[0], b[1]])
        } else {
            u16::from_be_bytes([b[0], b[1]])
        })
    };
    let read_u32 = |off: usize| -> Option<u32> {
        let end = off.checked_add(4)?;
        let b = tiff.get(off..end)?;
        Some(if le {
            u32::from_le_bytes([b[0], b[1], b[2], b[3]])
        } else {
            u32::from_be_bytes([b[0], b[1], b[2], b[3]])
        })
    };
    if read_u16(2)? != 42 {
        return None;
    }
    let ifd0 = read_u32(4)? as usize;
    let count = (read_u16(ifd0)? as usize).min(1024);
    for i in 0..count {
        let entry = ifd0.checked_add(2)?.checked_add(i.checked_mul(12)?)?;
        if entry.checked_add(12)? > tiff.len() {
            break;
        }
        let tag = read_u16(entry)?;
        let field_type = read_u16(entry.checked_add(2)?)?;
        let num_values = read_u32(entry.checked_add(4)?)?;
        if tag == 0x0112 && field_type == 3 && num_values == 1 {
            let val = read_u16(entry.checked_add(8)?)?;
            if (1..=8).contains(&val) {
                return Some(val);
            }
        }
    }
    None
}

/// Builds a minimal 26-byte big-endian TIFF EXIF payload containing ONLY the
/// Orientation tag (0x0112) and no other metadata.
fn build_minimal_orientation_exif(orientation: u16) -> Vec<u8> {
    let mut out = Vec::with_capacity(26);
    out.extend_from_slice(b"MM"); // big-endian
    out.extend_from_slice(&42u16.to_be_bytes());
    out.extend_from_slice(&8u32.to_be_bytes()); // IFD0 offset
    out.extend_from_slice(&1u16.to_be_bytes()); // 1 IFD entry
    out.extend_from_slice(&0x0112u16.to_be_bytes()); // Orientation tag
    out.extend_from_slice(&3u16.to_be_bytes()); // SHORT
    out.extend_from_slice(&1u32.to_be_bytes()); // count = 1
    out.extend_from_slice(&orientation.to_be_bytes());
    out.extend_from_slice(&[0x00, 0x00]); // padding in 4-byte value slot
    out.extend_from_slice(&0u32.to_be_bytes()); // next IFD = none
    out
}

fn temp_scratch_path(scratch_dir: &Path) -> PathBuf {
    let mut rand_suffix = [0u8; 8];
    rand::rng().fill_bytes(&mut rand_suffix);
    let hex: String = rand_suffix.iter().map(|b| format!("{b:02x}")).collect();
    scratch_dir.join(format!("strip-{hex}.tmp"))
}

/// Deletes `path` on drop unless [`disarm`] is called.
struct CleanupGuard {
    path: PathBuf,
    armed: bool,
}

impl CleanupGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for CleanupGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_file(&self.path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use img_parts::jpeg::Jpeg;
    use std::io::Write;

    fn rand_hex() -> String {
        let mut b = [0u8; 8];
        rand::rng().fill_bytes(&mut b);
        b.iter().map(|v| format!("{v:02x}")).collect()
    }

    fn tmp_dir() -> PathBuf {
        let d = std::env::temp_dir().join(format!("msgr-att-test-{}", rand_hex()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn write_pattern(path: &Path, size: usize) {
        let mut f = BufWriter::new(File::create(path).unwrap());
        let mut buf = [0u8; 4096];
        let mut written = 0usize;
        while written < size {
            let take = (size - written).min(buf.len());
            for (i, b) in buf[..take].iter_mut().enumerate() {
                *b = ((written + i).wrapping_mul(31).wrapping_add(7)) as u8;
            }
            f.write_all(&buf[..take]).unwrap();
            written += take;
        }
        f.flush().unwrap();
    }

    fn files_equal(a: &Path, b: &Path) -> bool {
        let fa = File::open(a).unwrap();
        let fb = File::open(b).unwrap();
        if fa.metadata().unwrap().len() != fb.metadata().unwrap().len() {
            return false;
        }
        let mut ra = BufReader::new(fa);
        let mut rb = BufReader::new(fb);
        let mut ba = [0u8; 8192];
        let mut bb = [0u8; 8192];
        loop {
            let na = ra.read(&mut ba).unwrap();
            let nb = rb.read(&mut bb).unwrap();
            if na != nb || ba[..na] != bb[..nb] {
                return false;
            }
            if na == 0 {
                return true;
            }
        }
    }

    #[test]
    fn roundtrip_various_sizes() {
        let dir = tmp_dir();
        let sizes = [
            0usize,
            1,
            511,
            512,
            513,
            CHUNK_SIZE - 1,
            CHUNK_SIZE,
            CHUNK_SIZE + 1,
            CHUNK_SIZE * 2,
            CHUNK_SIZE * 2 + 17,
            3 * 1024 * 1024 + 123, // > 3 MiB
        ];
        for size in sizes {
            let src = dir.join(format!("in_{size}"));
            let enc = dir.join(format!("enc_{size}"));
            let dec = dir.join(format!("dec_{size}"));
            write_pattern(&src, size);

            let info = encrypt_attachment_file(
                src.to_string_lossy().into_owned(),
                enc.to_string_lossy().into_owned(),
                false,
                None,
            )
            .unwrap();
            assert_eq!(info.key.len(), KEY_LEN);
            assert_eq!(info.digest.len(), DIGEST_LEN);
            assert_eq!(info.plaintext_size, size as u64);
            assert_eq!(info.padded_size, attachment_padded_size(size as u64));
            assert_eq!(
                info.ciphertext_size,
                attachment_expected_ciphertext_size(size as u64)
            );
            assert_eq!(fs::metadata(&enc).unwrap().len(), info.ciphertext_size);

            verify_attachment_file(
                enc.to_string_lossy().into_owned(),
                info.key.clone(),
                info.digest.clone(),
                info.plaintext_size,
            )
            .unwrap();

            decrypt_attachment_file(
                enc.to_string_lossy().into_owned(),
                dec.to_string_lossy().into_owned(),
                info.key,
                info.digest,
                info.plaintext_size,
            )
            .unwrap();

            assert!(files_equal(&src, &dec), "mismatch for size {size}");
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn padding_buckets_and_size_hiding() {
        assert_eq!(attachment_padded_size(0), 512);
        assert_eq!(attachment_padded_size(1), 512);
        assert_eq!(attachment_padded_size(512), 512);
        assert_eq!(attachment_padded_size(513), 544);
        // Monotonic and >= input, overhead bounded (~12%)
        let mut prev = 0;
        for &n in &[0u64, 1, 100, 512, 513, 1024, 1025, 65536, 1_000_000, 50_000_000] {
            let p = attachment_padded_size(n);
            assert!(p >= n);
            assert!(p >= prev);
            if n >= 512 {
                assert!((p as f64) <= (n as f64) * 1.13);
            }
            prev = p;
        }
    }

    #[test]
    fn rejects_tampering_reordering_truncation_append_wrong_key_and_digest() {
        let dir = tmp_dir();
        let src = dir.join("src");
        let enc = dir.join("enc");
        // 3 chunks (192 KiB)
        write_pattern(&src, CHUNK_SIZE * 2 + 5000);
        let info = encrypt_attachment_file(
            src.to_string_lossy().into_owned(),
            enc.to_string_lossy().into_owned(),
            false,
            None,
        )
        .unwrap();
        let orig_ct = fs::read(&enc).unwrap();

        let try_dec = |ct: &[u8], key: &[u8], digest: &[u8], plain_size: u64| -> AttachmentErrorKind {
            let p = dir.join(format!("t_{}", rand_hex()));
            let out = dir.join(format!("o_{}", rand_hex()));
            fs::write(&p, ct).unwrap();
            let err = decrypt_attachment_file(
                p.to_string_lossy().into_owned(),
                out.to_string_lossy().into_owned(),
                key.to_vec(),
                digest.to_vec(),
                plain_size,
            )
            .unwrap_err();
            assert!(!out.exists(), "partial plaintext must not remain on disk");
            err.kind
        };

        // 1. Wrong digest (checked before decryption)
        let mut bad_digest = info.digest.clone();
        bad_digest[0] ^= 0xFF;
        assert_eq!(
            try_dec(&orig_ct, &info.key, &bad_digest, info.plaintext_size),
            AttachmentErrorKind::DigestMismatch
        );

        // 2. Wrong key (even with matching digest)
        let mut bad_key = info.key.clone();
        bad_key[0] ^= 0x01;
        assert_eq!(
            try_dec(&orig_ct, &bad_key, &info.digest, info.plaintext_size),
            AttachmentErrorKind::AuthenticationFailed
        );

        // 3. Modified byte in header (with recomputed digest -> AEAD fails)
        let mut mod_hdr = orig_ct.clone();
        mod_hdr[10] ^= 0x01;
        let mod_hdr_digest = Sha256::digest(&mod_hdr).to_vec();
        assert_eq!(
            try_dec(&mod_hdr, &info.key, &mod_hdr_digest, info.plaintext_size),
            AttachmentErrorKind::AuthenticationFailed
        );

        // 4. Modified byte in chunk 0 and chunk 1 (with recomputed digest -> AEAD fails)
        for offset in [HEADER_LEN + 100, HEADER_LEN + CHUNK_SIZE + TAG_LEN + 100] {
            let mut mod_ct = orig_ct.clone();
            mod_ct[offset] ^= 0x80;
            let d = Sha256::digest(&mod_ct).to_vec();
            assert_eq!(
                try_dec(&mod_ct, &info.key, &d, info.plaintext_size),
                AttachmentErrorKind::AuthenticationFailed
            );
        }

        // 5. Swapped chunk 0 and chunk 1 (with recomputed digest -> AEAD fails)
        let chunk_ct_size = CHUNK_SIZE + TAG_LEN;
        let mut swapped = orig_ct.clone();
        let c0 = orig_ct[HEADER_LEN..HEADER_LEN + chunk_ct_size].to_vec();
        let c1 = orig_ct[HEADER_LEN + chunk_ct_size..HEADER_LEN + 2 * chunk_ct_size].to_vec();
        swapped[HEADER_LEN..HEADER_LEN + chunk_ct_size].copy_from_slice(&c1);
        swapped[HEADER_LEN + chunk_ct_size..HEADER_LEN + 2 * chunk_ct_size].copy_from_slice(&c0);
        let swapped_digest = Sha256::digest(&swapped).to_vec();
        assert_eq!(
            try_dec(&swapped, &info.key, &swapped_digest, info.plaintext_size),
            AttachmentErrorKind::AuthenticationFailed
        );

        // 6. Dropped middle chunk (size mismatch -> InvalidFormat)
        let mut dropped = Vec::new();
        dropped.extend_from_slice(&orig_ct[..HEADER_LEN + chunk_ct_size]);
        dropped.extend_from_slice(&orig_ct[HEADER_LEN + 2 * chunk_ct_size..]);
        let dropped_digest = Sha256::digest(&dropped).to_vec();
        assert_eq!(
            try_dec(&dropped, &info.key, &dropped_digest, info.plaintext_size),
            AttachmentErrorKind::InvalidFormat
        );

        // 7. Truncation after a full chunk (even if attacker adjusts claimed plaintext_size to 1 chunk -> final_flag fails AEAD!)
        let trunc = orig_ct[..HEADER_LEN + chunk_ct_size].to_vec();
        let trunc_digest = Sha256::digest(&trunc).to_vec();
        assert_eq!(
            try_dec(&trunc, &info.key, &trunc_digest, CHUNK_SIZE as u64),
            AttachmentErrorKind::AuthenticationFailed
        );

        // 8. Appended extra chunk -> size mismatch
        let mut appended = orig_ct.clone();
        appended.extend_from_slice(&c0);
        let appended_digest = Sha256::digest(&appended).to_vec();
        assert_eq!(
            try_dec(&appended, &info.key, &appended_digest, info.plaintext_size),
            AttachmentErrorKind::InvalidFormat
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn streams_large_file_without_loading_into_memory() {
        let dir = tmp_dir();
        let src = dir.join("large.bin");
        let enc = dir.join("large.enc");
        let dec = dir.join("large.dec");
        // 24 MiB file (384 chunks)
        let size = 24 * 1024 * 1024;
        write_pattern(&src, size);

        let info = encrypt_attachment_file(
            src.to_string_lossy().into_owned(),
            enc.to_string_lossy().into_owned(),
            false,
            None,
        )
        .unwrap();
        assert_eq!(info.plaintext_size, size as u64);

        decrypt_attachment_file(
            enc.to_string_lossy().into_owned(),
            dec.to_string_lossy().into_owned(),
            info.key,
            info.digest,
            info.plaintext_size,
        )
        .unwrap();

        assert!(files_equal(&src, &dec));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn strips_exif_gps_from_jpeg_before_encryption() {
        let dir = tmp_dir();
        let src = dir.join("photo.jpg");
        let enc = dir.join("photo.enc");
        let dec = dir.join("photo.dec.jpg");

        // Build a minimal valid JPEG containing an APP1 EXIF segment with fake GPS data.
        let gps_marker = b"Exif\x00\x00GPS_LAT_55.7558_LON_37.6173";
        let mut jpg = Vec::new();
        jpg.extend_from_slice(&[0xFF, 0xD8]); // SOI
        // APP1 segment
        jpg.extend_from_slice(&[0xFF, 0xE1]);
        let app1_len = (gps_marker.len() + 2) as u16;
        jpg.extend_from_slice(&app1_len.to_be_bytes());
        jpg.extend_from_slice(gps_marker);
        // COM segment
        let comment = b"Secret camera comment";
        jpg.extend_from_slice(&[0xFF, 0xFE]);
        let com_len = (comment.len() + 2) as u16;
        jpg.extend_from_slice(&com_len.to_be_bytes());
        jpg.extend_from_slice(comment);
        // Minimal SOS + EOI
        jpg.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00, 0x00]);
        jpg.extend_from_slice(&[0xFF, 0xD9]); // EOI
        fs::write(&src, &jpg).unwrap();

        let info = encrypt_attachment_file(
            src.to_string_lossy().into_owned(),
            enc.to_string_lossy().into_owned(),
            true,
            Some(dir.join("scratch").to_string_lossy().into_owned()),
        )
        .unwrap();

        decrypt_attachment_file(
            enc.to_string_lossy().into_owned(),
            dec.to_string_lossy().into_owned(),
            info.key.clone(),
            info.digest,
            info.plaintext_size,
        )
        .unwrap();

        let out = fs::read(&dec).unwrap();
        assert!(out.starts_with(&[0xFF, 0xD8]));
        assert!(out.ends_with(&[0xFF, 0xD9]));
        assert!(
            !out.windows(b"GPS_LAT".len()).any(|w| w == b"GPS_LAT"),
            "GPS EXIF data must not survive into encrypted attachment"
        );
        assert!(
            !out.windows(b"Secret camera".len()).any(|w| w == b"Secret camera"),
            "JPEG comment must not survive into encrypted attachment"
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn preserves_exif_orientation_while_stripping_gps_and_camera_tags() {
        let dir = tmp_dir();
        let src = dir.join("oriented.jpg");
        let enc = dir.join("oriented.enc");
        let dec = dir.join("oriented.dec.jpg");

        // Build a valid TIFF EXIF block with 2 entries:
        // 1. Make (0x010F, ASCII) -> "SecretPhoneGPS"
        // 2. Orientation (0x0112, SHORT) -> 6 (rotate 90 CW)
        let mut tiff = Vec::new();
        tiff.extend_from_slice(b"MM"); // big-endian
        tiff.extend_from_slice(&42u16.to_be_bytes());
        tiff.extend_from_slice(&8u32.to_be_bytes()); // IFD0 offset
        tiff.extend_from_slice(&2u16.to_be_bytes()); // 2 entries
        let make_val = b"SecretPhoneGPS\0";
        let make_off = 8u32 + 2 + 2 * 12 + 4; // 38
        // Entry 1: Make (0x010F), ASCII (2), count = make_val.len(), offset = make_off
        tiff.extend_from_slice(&0x010Fu16.to_be_bytes());
        tiff.extend_from_slice(&2u16.to_be_bytes());
        tiff.extend_from_slice(&(make_val.len() as u32).to_be_bytes());
        tiff.extend_from_slice(&make_off.to_be_bytes());
        // Entry 2: Orientation (0x0112), SHORT (3), count = 1, value = 6
        tiff.extend_from_slice(&0x0112u16.to_be_bytes());
        tiff.extend_from_slice(&3u16.to_be_bytes());
        tiff.extend_from_slice(&1u32.to_be_bytes());
        tiff.extend_from_slice(&6u16.to_be_bytes());
        tiff.extend_from_slice(&[0x00, 0x00]);
        // Next IFD = 0
        tiff.extend_from_slice(&0u32.to_be_bytes());
        tiff.extend_from_slice(make_val);

        let mut app1 = Vec::new();
        app1.extend_from_slice(b"Exif\x00\x00");
        app1.extend_from_slice(&tiff);

        let mut jpg = Vec::new();
        jpg.extend_from_slice(&[0xFF, 0xD8]);
        jpg.extend_from_slice(&[0xFF, 0xE1]);
        jpg.extend_from_slice(&((app1.len() + 2) as u16).to_be_bytes());
        jpg.extend_from_slice(&app1);
        jpg.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00, 0x00]);
        jpg.extend_from_slice(&[0xFF, 0xD9]);
        fs::write(&src, &jpg).unwrap();

        let info = encrypt_attachment_file(
            src.to_string_lossy().into_owned(),
            enc.to_string_lossy().into_owned(),
            true,
            Some(dir.join("scratch").to_string_lossy().into_owned()),
        )
        .unwrap();

        decrypt_attachment_file(
            enc.to_string_lossy().into_owned(),
            dec.to_string_lossy().into_owned(),
            info.key.clone(),
            info.digest,
            info.plaintext_size,
        )
        .unwrap();

        let out = fs::read(&dec).unwrap();
        assert!(
            !out.windows(b"SecretPhoneGPS".len())
                .any(|w| w == b"SecretPhoneGPS"),
            "Make/GPS metadata must be stripped"
        );
        let parsed = Jpeg::from_bytes(out.into()).unwrap();
        let exif = parsed.exif().expect("minimal Orientation EXIF must be kept");
        assert_eq!(extract_exif_orientation(exif.as_ref()), Some(6));

        // Streaming JPEG stripper also preserves Orientation and strips Make/GPS.
        let mut streamed = Vec::new();
        stream_strip_jpeg(&src, &mut streamed).unwrap();
        assert!(!streamed
            .windows(b"SecretPhoneGPS".len())
            .any(|w| w == b"SecretPhoneGPS"));
        let parsed2 = Jpeg::from_bytes(streamed.into()).unwrap();
        assert_eq!(
            parsed2
                .exif()
                .and_then(|e| extract_exif_orientation(e.as_ref())),
            Some(6)
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn io_errors_distinguish_disk_full_and_name_too_long() {
        assert_eq!(
            AttachmentError::io(io::Error::from_raw_os_error(28)).kind,
            AttachmentErrorKind::DiskFull
        );
        assert_eq!(
            AttachmentError::io(io::Error::from_raw_os_error(36)).kind,
            AttachmentErrorKind::NameTooLong
        );
        assert_eq!(
            AttachmentError::io(io::Error::new(io::ErrorKind::PermissionDenied, "denied")).kind,
            AttachmentErrorKind::Io
        );
    }
}
