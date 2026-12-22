//! FileKey's file format: identities, headers, metadata, encryption to yourself (suite 0x02), and decryption of both
//! suites. A port of filekey.app's own code (`reference/src`) and of the Mac app's. Those two and the shared test
//! vectors (`reference/test/vectors.json`) say what's right; `tests/` holds this one to them.

use crate::bytes::{ByteSource, Reader, decode_utf8_strict, random, read_up_to, sha256};
use crate::error::{Error, Result};
use crate::wordlist::BIP39_ENGLISH;
use aes_gcm::aead::AeadInOut;
use aes_gcm::aead::inout::InOutBuf;
use aes_gcm::{Aes256Gcm, KeyInit};
use hkdf::Hkdf;
use hpke::{Deserializable, OpModeR};
use p256::elliptic_curve::sec1::ToSec1Point;
use sha2::Sha256;
use std::collections::HashSet;
use subtle::ConstantTimeEq;
use zeroize::Zeroizing;

pub const MAGIC: [u8; 4] = *b"FKEY";
/// FileKey Vault's packages start with this, and end in .filekey too.
pub const VAULT_MAGIC: [u8; 4] = *b"FKSP";
pub const FORMAT_VERSION: u8 = 0x01;
/// Encrypted for someone by someone (HPKE in its Auth mode). This app opens these and never makes them.
pub const SUITE_HPKE: u8 = 0x01;
/// Encrypted for yourself.
pub const SUITE_SELF: u8 = 0x02;
pub const HEADER_LEN: usize = 12;
pub const PK_LEN: usize = 65;
pub const TAG_LEN: usize = 16;
pub const CHUNK_SIZE: usize = 65_536;
pub const SELF_SALT_LEN: usize = 32;
pub const DEFAULT_RP_ID: &str = "filekey.app";

const MAX_CHUNKS: u64 = 1 << 32;
const NS_TAG_LEN: usize = 4;
const METADATA_VERSION: u8 = 0x01;
const METADATA_MAX: usize = 1_048_576;
const METADATA_CT_MIN: u32 = 17;
const METADATA_CT_MAX: u32 = 1_048_592;
const METADATA_NONCE: [u8; 12] = [0; 12];
/// The biggest whole number JavaScript keeps exactly, so the biggest filekey.app can take.
const MAX_SAFE_INTEGER: u64 = 9_007_199_254_740_991;

const LABEL_PRF_INPUT: &[u8] = b"FILEKEY-v1/prf-input/identity";
const LABEL_MASTER_PRK: &[u8] = b"FILEKEY-v1/master-prk";
const LABEL_IDENTITY_KEM: &[u8] = b"FILEKEY-v1/identity-kem";
const LABEL_HPKE_INFO: &[u8] = b"FILEKEY-v1/hpke-info";
const LABEL_PAYLOAD_KEY: &[u8] = b"FILEKEY-v1 payload-key";
const LABEL_METADATA_KEY: &[u8] = b"FILEKEY-v1 metadata-key";
const LABEL_SELF_PAYLOAD_KEY: &[u8] = b"FILEKEY-v1/self-payload-key";
const LABEL_SELF_METADATA_KEY: &[u8] = b"FILEKEY-v1/self-metadata-key";
const LABEL_FINGERPRINT: &[u8] = b"FILEKEY-v1/fingerprint";

/// What FileKey gives a passkey's PRF (SPEC 4.1): 32 bytes that never change. Whatever asks the passkey hashes it once
/// more, as WebAuthn has it. The Windows passkey API does that itself; a security key or a phone is given the hash.
pub fn prf_input() -> [u8; 32] {
    sha256(LABEL_PRF_INPUT)
}

// The site a file belongs to (SPEC 4.4, 8.5)

/// A FileKey site: its passkeys' RP ID, and the 4-byte tag its files carry.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Namespace {
    rp_id: String,
    tag: [u8; NS_TAG_LEN],
}

impl Namespace {
    pub fn new(rp_id: &str) -> Result<Self> {
        check_rp_id(rp_id)?;
        let hash = sha256(rp_id.as_bytes());
        Ok(Self { rp_id: rp_id.to_owned(), tag: [hash[0], hash[1], hash[2], hash[3]] })
    }

    /// filekey.app, the one site this app works with.
    pub fn filekey_app() -> Self {
        Self::new(DEFAULT_RP_ID).expect("filekey.app is a well-formed RP ID")
    }

    pub fn rp_id(&self) -> &str {
        &self.rp_id
    }

    pub fn tag(&self) -> [u8; 4] {
        self.tag
    }

    /// Its RP ID with its length in front, as it goes in what keys are made from. An RP ID is at most 253 bytes long.
    fn rp_id_with_length(&self) -> Vec<u8> {
        let mut out = vec![self.rp_id.len() as u8];
        out.extend_from_slice(self.rp_id.as_bytes());
        out
    }
}

fn check_rp_id(rp_id: &str) -> Result<()> {
    if !(1..=253).contains(&rp_id.len()) {
        return Err(Error::bare("rpid_length"));
    }
    if !rp_id.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-') {
        return Err(Error::bare("rpid_charset"));
    }
    if rp_id.ends_with('.') {
        return Err(Error::bare("rpid_trailing_dot"));
    }
    for label in rp_id.split('.') {
        if !(1..=63).contains(&label.len()) {
            return Err(Error::bare("rpid_label"));
        }
        if label.starts_with('-') || label.ends_with('-') {
            return Err(Error::bare("rpid_label_hyphen"));
        }
        if label.get(2..4) == Some("--") && !label.starts_with("xn--") {
            return Err(Error::bare("rpid_reserved_prefix"));
        }
    }
    Ok(())
}

// Keys and identities (SPEC 4.2, 4.3)

type Secret = Zeroizing<[u8; 32]>;

fn hkdf_extract(salt: &[u8], ikm: &[u8]) -> Secret {
    let (prk, _) = Hkdf::<Sha256>::extract(Some(salt), ikm);
    Zeroizing::new(prk.into())
}

fn hkdf_expand(prk: &[u8; 32], info: &[&[u8]]) -> Secret {
    let mut out = Zeroizing::new([0u8; 32]);
    Hkdf::<Sha256>::from_prk(prk)
        .and_then(|h| h.expand_multi_info(info, out.as_mut()).map_err(|_| hkdf::InvalidPrkLength))
        .expect("a PRK of 32 bytes gives 32 more");
    out
}

/// RFC 9180's DeriveKeyPair for DHKEM(P-256, HKDF-SHA256): the first candidate that's a scalar of the curve.
fn derive_key_pair(ikm: &[u8; 32]) -> Result<p256::SecretKey> {
    const SUITE: [u8; 5] = [b'K', b'E', b'M', 0x00, 0x10];
    let labeled = Zeroizing::new([b"HPKE-v1".as_slice(), &SUITE, b"dkp_prk", ikm].concat());
    let prk = hkdf_extract(&[], &labeled);
    for counter in 0..=255u8 {
        let candidate = hkdf_expand(&prk, &[&[0x00, 0x20], b"HPKE-v1", &SUITE, b"candidate", &[counter]]);
        // Zero and anything past the curve's order are refused here.
        if let Ok(key) = p256::SecretKey::from_slice(candidate.as_ref()) {
            return Ok(key);
        }
    }
    Err(Error::new("derive_keypair", "couldn't make a P-256 key pair"))
}

/// What tells one identity from another at a glance.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Fingerprint {
    /// Six words (SPEC 4.7).
    pub words: String,
    /// The first 4 bytes of its hash, in lowercase hex.
    pub hex: String,
}

impl Fingerprint {
    /// The passkey code, as filekey.app shows it under Your FileKey: `B29F 9A14`.
    pub fn code(&self) -> String {
        let upper = self.hex.to_ascii_uppercase();
        format!("{} {}", &upper[..4], &upper[4..])
    }
}

pub fn fingerprint(static_pk: &[u8; PK_LEN]) -> Fingerprint {
    let hash = sha256(&[LABEL_FINGERPRINT, static_pk].concat());
    let words: Vec<&str> = (0..6).map(|k| BIP39_ENGLISH[eleven_bits(&hash, k)]).collect();
    Fingerprint { words: words.join(" "), hex: crate::bytes::hex(&hash[..4]) }
}

/// The `k`th group of 11 bits in `bytes`, which is what a BIP39 word stands for.
pub(crate) fn eleven_bits(bytes: &[u8], k: usize) -> usize {
    (0..11).fold(0, |index, j| {
        let at = 11 * k + j;
        index << 1 | usize::from(bytes[at / 8] >> (7 - at % 8) & 1)
    })
}

/// Who someone is on one site: the keys a passkey's PRF output gives. Kept in memory only, and wiped when dropped.
pub struct Identity {
    namespace: Namespace,
    master_prk: Secret,
    private_key: p256::SecretKey,
    static_pk: [u8; PK_LEN],
}

impl Identity {
    /// From a passkey's PRF output.
    pub fn from_prf(prf: &[u8; 32], namespace: &Namespace) -> Result<Self> {
        Self::from_master_prk(&hkdf_extract(LABEL_MASTER_PRK, prf), namespace)
    }

    /// From what a recovery code holds.
    pub fn from_master_prk(master_prk: &[u8; 32], namespace: &Namespace) -> Result<Self> {
        let ikm = hkdf_expand(master_prk, &[LABEL_IDENTITY_KEM, namespace.rp_id.as_bytes()]);
        let private_key = derive_key_pair(&ikm)?;
        let point = private_key.public_key().to_sec1_point(false);
        let static_pk = point.as_bytes().try_into().expect("an uncompressed P-256 point is 65 bytes");
        Ok(Self { namespace: namespace.clone(), master_prk: Zeroizing::new(*master_prk), private_key, static_pk })
    }

    pub fn namespace(&self) -> &Namespace {
        &self.namespace
    }

    pub fn static_pk(&self) -> &[u8; PK_LEN] {
        &self.static_pk
    }

    pub fn fingerprint(&self) -> Fingerprint {
        fingerprint(&self.static_pk)
    }

    /// Whether both are the same identity.
    pub fn is(&self, other: &Identity) -> bool {
        self.namespace == other.namespace && self.holds(&other.master_prk)
    }

    pub(crate) fn holds(&self, master_prk: &[u8; 32]) -> bool {
        self.master_prk.ct_eq(master_prk).into()
    }

    /// What the recovery code is made of.
    pub(crate) fn master_prk(&self) -> &[u8; 32] {
        &self.master_prk
    }
}

// The header (SPEC 5, 6)

fn header(tag: [u8; 4], suite: u8) -> [u8; HEADER_LEN] {
    let mut out = [0u8; HEADER_LEN];
    out[..4].copy_from_slice(&MAGIC);
    out[4] = FORMAT_VERSION;
    out[5] = suite;
    out[8..].copy_from_slice(&tag);
    out
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ParsedHeader {
    pub suite: u8,
    pub tag: [u8; 4],
}

/// Read a header (SPEC 7.2 step 1), with filekey.app's error codes.
pub fn parse_header(bytes: &[u8]) -> Result<ParsedHeader> {
    let h: &[u8; HEADER_LEN] = bytes.try_into().map_err(|_| Error::bare("header_length"))?;
    if h[..4] != MAGIC {
        return Err(Error::new("bad_magic", "not an FKEY file"));
    }
    if h[4] != FORMAT_VERSION {
        return Err(Error::bare("format_version"));
    }
    if h[5] != SUITE_HPKE && h[5] != SUITE_SELF {
        return Err(Error::bare("suite_id"));
    }
    if h[6] != 0 {
        return Err(Error::bare("flags_nonzero"));
    }
    if h[7] != 0 {
        return Err(Error::bare("reserved_nonzero"));
    }
    Ok(ParsedHeader { suite: h[5], tag: [h[8], h[9], h[10], h[11]] })
}

/// A chunk's nonce: its number in 11 bytes, then 1 for the last chunk and 0 for any other.
fn chunk_nonce(index: u64, last: bool) -> [u8; 12] {
    let mut out = [0u8; 12];
    out[3..11].copy_from_slice(&index.to_be_bytes());
    out[11] = u8::from(last);
    out
}

/// Check a public key: 65 bytes, uncompressed, and a point of the curve.
fn check_public_key(raw: &[u8], what: &str) -> Result<()> {
    if raw.len() != PK_LEN {
        return Err(Error::new("pk_length", format!("{what} length {} != 65", raw.len())));
    }
    if raw[0] != 0x04 {
        return Err(Error::new("pk_prefix", format!("{what} leading byte != 0x04")));
    }
    p256::PublicKey::from_sec1_bytes(raw)
        .map(|_| ())
        .map_err(|_| Error::new("pk_invalid", format!("{what} is not a valid P-256 point")))
}

// Metadata (SPEC 5.4.1)

/// What a locked file says about the file in it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Metadata {
    pub filename: String,
    pub mime_type: String,
    /// How big the file is. Decryption checks it.
    pub original_size: u64,
    /// When it was locked, in milliseconds since 1970. 0 when that isn't known.
    pub created_at_unix_ms: u64,
    /// More, by name, in order.
    pub extras: Vec<(String, Vec<u8>)>,
}

impl Metadata {
    /// The value of the extra called `key`, if it has one.
    pub fn extra(&self, key: &str) -> Option<&[u8]> {
        self.extras.iter().find(|(k, _)| k == key).map(|(_, value)| value.as_slice())
    }
}

fn check_filename(name: &[u8]) -> Result<()> {
    if name.is_empty() {
        return Ok(());
    }
    for b in name {
        if *b <= 0x1f || *b == 0x7f {
            return Err(Error::bare("filename_control"));
        }
        if *b == b'/' || *b == b'\\' {
            return Err(Error::bare("filename_separator"));
        }
    }
    if name.starts_with(b" ") || name.ends_with(b" ") {
        return Err(Error::bare("filename_space"));
    }
    match decode_utf8_strict(name) {
        None => Err(Error::bare("filename_utf8")),
        Some("." | "..") => Err(Error::bare("filename_dotdot")),
        Some(_) => Ok(()),
    }
}

pub(crate) fn encode_metadata(m: &Metadata) -> Result<Vec<u8>> {
    let name = m.filename.as_bytes();
    if name.len() > 65_535 {
        return Err(Error::bare("filename_length"));
    }
    check_filename(name)?;
    if m.mime_type.len() > 256 {
        return Err(Error::bare("mime_length"));
    }
    if m.original_size > MAX_SAFE_INTEGER {
        return Err(Error::bare("size_invalid"));
    }
    if m.created_at_unix_ms > MAX_SAFE_INTEGER {
        return Err(Error::bare("created_invalid"));
    }
    if m.extras.len() > 256 {
        return Err(Error::bare("extras_count"));
    }
    let mut out = vec![METADATA_VERSION];
    out.extend_from_slice(&(name.len() as u32).to_be_bytes());
    out.extend_from_slice(name);
    out.extend_from_slice(&(m.mime_type.len() as u32).to_be_bytes());
    out.extend_from_slice(m.mime_type.as_bytes());
    out.extend_from_slice(&m.original_size.to_be_bytes());
    out.extend_from_slice(&m.created_at_unix_ms.to_be_bytes());
    out.extend_from_slice(&(m.extras.len() as u16).to_be_bytes());
    let mut seen = HashSet::new();
    for (key, value) in &m.extras {
        if !(1..=256).contains(&key.len()) {
            return Err(Error::bare("extras_key_length"));
        }
        if value.len() > 65_536 {
            return Err(Error::bare("extras_value_length"));
        }
        if !seen.insert(key) {
            return Err(Error::bare("extras_duplicate"));
        }
        out.extend_from_slice(&(key.len() as u16).to_be_bytes());
        out.extend_from_slice(key.as_bytes());
        out.extend_from_slice(&(value.len() as u32).to_be_bytes());
        out.extend_from_slice(value);
    }
    if out.len() > METADATA_MAX {
        return Err(Error::bare("metadata_too_large"));
    }
    Ok(out)
}

/// Read metadata and check every rule it has, in filekey.app's order and with its error codes.
pub(crate) fn decode_metadata(plaintext: &[u8]) -> Result<Metadata> {
    if plaintext.len() > METADATA_MAX {
        return Err(Error::bare("metadata_too_large"));
    }
    let mut r = Reader::new(plaintext);
    if r.u8()? != METADATA_VERSION {
        return Err(Error::bare("metadata_version"));
    }
    let name_len = r.u32()?;
    if name_len > 65_535 {
        return Err(Error::bare("filename_length"));
    }
    let name = r.take(name_len as usize)?;
    check_filename(name)?;
    let filename = decode_utf8_strict(name).unwrap_or_default().to_owned();

    let mime_len = r.u32()?;
    if mime_len > 256 {
        return Err(Error::bare("mime_length"));
    }
    let mime_type = decode_utf8_strict(r.take(mime_len as usize)?).ok_or_else(|| Error::bare("mime_utf8"))?.to_owned();

    let original_size = r.u64()?;
    let created_at_unix_ms = r.u64()?;

    let count = r.u16()?;
    if count > 256 {
        return Err(Error::bare("extras_count"));
    }
    let mut extras = Vec::new();
    let mut seen = HashSet::new();
    for _ in 0..count {
        let key_len = r.u16()?;
        if !(1..=256).contains(&key_len) {
            return Err(Error::bare("extras_key_length"));
        }
        let key = decode_utf8_strict(r.take(key_len.into())?).ok_or_else(|| Error::bare("extras_key_utf8"))?;
        if !seen.insert(key) {
            return Err(Error::bare("extras_duplicate"));
        }
        let value_len = r.u32()?;
        if value_len > 65_536 {
            return Err(Error::bare("extras_value_length"));
        }
        extras.push((key.to_owned(), r.take(value_len as usize)?.to_vec()));
    }
    if r.remaining() != 0 {
        return Err(Error::new("metadata_trailing", format!("{} trailing bytes", r.remaining())));
    }
    if original_size > MAX_SAFE_INTEGER {
        return Err(Error::bare("size_too_large"));
    }
    if created_at_unix_ms > MAX_SAFE_INTEGER {
        return Err(Error::bare("created_too_large"));
    }
    Ok(Metadata { filename, mime_type, original_size, created_at_unix_ms, extras })
}

// AES-256-GCM

fn cipher(key: &[u8; 32]) -> Aes256Gcm {
    Aes256Gcm::new(key.into())
}

/// Encrypt all of `buf` but its last 16 bytes where it is, and put the tag in those.
fn seal(key: &Aes256Gcm, nonce: [u8; 12], aad: &[u8], buf: &mut [u8]) -> Result<()> {
    let (text, tag) = buf.split_at_mut(buf.len() - TAG_LEN);
    let made = key
        .encrypt_inout_detached(&nonce.into(), aad, InOutBuf::from(text))
        .map_err(|_| Error::new("seal_failed", "AES-GCM couldn't encrypt"))?;
    tag.copy_from_slice(&made);
    Ok(())
}

/// Check and decrypt `buf`, a ciphertext with its tag at the end, where it is. Gives the plaintext, which is all of it
/// but the tag.
fn open<'a>(key: &Aes256Gcm, nonce: [u8; 12], aad: &[u8], buf: &'a mut [u8]) -> Result<&'a [u8]> {
    if buf.len() < TAG_LEN {
        return Err(Error::bare("incomplete_chunk"));
    }
    let (text, tag) = buf.split_at_mut(buf.len() - TAG_LEN);
    let tag: [u8; TAG_LEN] = (&*tag).try_into().expect("split off as 16 bytes");
    key.decrypt_inout_detached(&nonce.into(), aad, InOutBuf::from(&mut *text), &tag.into())
        .map_err(|_| Error::new("auth_failed", "AEAD authentication failed"))?;
    Ok(text)
}

// Encrypting to yourself (SPEC 5.6, 6.5)

struct FileKeys {
    payload: Aes256Gcm,
    metadata: Aes256Gcm,
}

fn self_keys(identity: &Identity, salt: &[u8; SELF_SALT_LEN]) -> FileKeys {
    let rp_id = identity.namespace.rp_id_with_length();
    let key = |label: &[u8]| cipher(&hkdf_expand(&identity.master_prk, &[label, &rp_id, salt]));
    FileKeys { payload: key(LABEL_SELF_PAYLOAD_KEY), metadata: key(LABEL_SELF_METADATA_KEY) }
}

/// Called with how far a source has been read, in bytes. An error from it stops the work.
pub type Progress<'a> = &'a mut dyn FnMut(u64) -> Result<()>;
/// Called with each piece of output, in order.
pub type Write<'a> = &'a mut dyn FnMut(&[u8]) -> Result<()>;

/// Encrypt `source` for `identity` itself. `metadata`'s size is taken from the source, whatever it says.
pub fn self_encrypt(
    identity: &Identity,
    source: &dyn ByteSource,
    metadata: &Metadata,
    progress: Progress,
    write: Write,
) -> Result<()> {
    self_encrypt_with_salt(identity, source, metadata, random()?, progress, write)
}

/// The same with a given salt, so the tests can hold the result to filekey.app's byte for byte. Nothing else may use
/// it: the same salt twice would use the same keys twice.
#[doc(hidden)]
pub fn self_encrypt_with_salt(
    identity: &Identity,
    source: &dyn ByteSource,
    metadata: &Metadata,
    salt: [u8; SELF_SALT_LEN],
    progress: Progress,
    write: Write,
) -> Result<()> {
    let metadata = encode_metadata(&Metadata { original_size: source.size(), ..metadata.clone() })?;
    self_encrypt_encoded(identity, source, &metadata, salt, progress, write)
}

/// The encryption itself, given metadata as it goes in the file. The tests give it metadata that breaks a rule, which
/// `encode_metadata` would refuse to write.
pub(crate) fn self_encrypt_encoded(
    identity: &Identity,
    source: &dyn ByteSource,
    metadata: &[u8],
    salt: [u8; SELF_SALT_LEN],
    progress: Progress,
    write: Write,
) -> Result<()> {
    let aad = [header(identity.namespace.tag, SUITE_SELF).as_slice(), &salt].concat();
    write_encrypted(&self_keys(identity, &salt), &aad, source, metadata, progress, write)
}

/// Both suites' files go on the same way after the part that says whose they are, `aad`: the metadata, then the payload in
/// chunks.
fn write_encrypted(keys: &FileKeys, aad: &[u8], source: &dyn ByteSource, metadata: &[u8], progress: Progress, write: Write) -> Result<()> {
    let mut head = aad.to_vec();
    let metadata_len = (metadata.len() + TAG_LEN) as u32;
    if !(METADATA_CT_MIN..=METADATA_CT_MAX).contains(&metadata_len) {
        return Err(Error::bare("metadata_ct_bounds"));
    }
    head.extend_from_slice(&metadata_len.to_be_bytes());
    let start = head.len();
    head.extend_from_slice(metadata);
    head.extend_from_slice(&[0; TAG_LEN]);
    seal(&keys.metadata, METADATA_NONCE, aad, &mut head[start..])?;
    write(&head)?;

    let size = source.size();
    let chunks = size.div_ceil(CHUNK_SIZE as u64).max(1);
    if chunks > MAX_CHUNKS {
        return Err(Error::bare("chunk_overflow"));
    }
    let mut buf = Zeroizing::new(vec![0u8; CHUNK_SIZE + TAG_LEN]);
    for i in 0..chunks {
        let start = i * CHUNK_SIZE as u64;
        let end = (start + CHUNK_SIZE as u64).min(size);
        let len = (end - start) as usize;
        let got = source.read_at(start, &mut buf[..len])?;
        if got != len {
            return Err(Error::new("source_short_read", format!("read {got} bytes, expected {len}")));
        }
        seal(&keys.payload, chunk_nonce(i, i == chunks - 1), aad, &mut buf[..len + TAG_LEN])?;
        write(&buf[..len + TAG_LEN])?;
        progress(end)?;
    }
    Ok(())
}

/// Encrypt for someone else, as filekey.app does when a file is sent (suite 0x01). This app only opens those, so it's here
/// for the tests alone.
#[cfg(test)]
pub(crate) fn encrypt_for(from: &Identity, to: &Identity, plaintext: &[u8], metadata: &Metadata) -> Vec<u8> {
    use hpke::{OpModeS, Serializable};
    type Kem = hpke::kem::DhP256HkdfSha256;
    let head = header(to.namespace.tag, SUITE_HPKE);
    let info = [LABEL_HPKE_INFO, &head, &from.static_pk, &to.static_pk, &to.namespace.rp_id_with_length()].concat();
    let private = <Kem as hpke::Kem>::PrivateKey::from_bytes(&from.private_key.to_bytes()).unwrap();
    let public = |pk: &[u8]| <Kem as hpke::Kem>::PublicKey::from_bytes(pk).unwrap();
    let mode = OpModeS::Auth((private, public(&from.static_pk)));
    let (enc, context) =
        hpke::setup_sender::<hpke::aead::AesGcm256, hpke::kdf::HkdfSha256, Kem>(&mode, &public(&to.static_pk), &info).unwrap();
    let key = |label: &[u8]| {
        let mut out = [0u8; 32];
        context.export(label, &mut out).unwrap();
        cipher(&out)
    };
    let keys = FileKeys { payload: key(LABEL_PAYLOAD_KEY), metadata: key(LABEL_METADATA_KEY) };
    let aad = [&head[..], &from.static_pk, &enc.to_bytes()].concat();
    let metadata = encode_metadata(&Metadata { original_size: plaintext.len() as u64, ..metadata.clone() }).unwrap();
    let mut out = Vec::new();
    write_encrypted(&keys, &aad, &crate::bytes::MemorySource(plaintext), &metadata, &mut |_| Ok(()), &mut |bytes| {
        out.extend_from_slice(bytes);
        Ok(())
    })
    .unwrap();
    out
}

// Decrypting (SPEC 7.2), both suites

/// A locked file whose head and metadata have been checked and read. What's in it is only to be trusted once
/// `read_payload` has come to its end.
pub struct OpenedFile {
    pub metadata: Metadata,
    pub suite: u8,
    pub namespace: Namespace,
    /// Suite 0x01: whose it's from, proven. Suite 0x02: yours.
    pub sender_pk: [u8; PK_LEN],
    /// You locked it yourself.
    pub self_encrypted: bool,
    payload_start: u64,
    payload_key: Aes256Gcm,
    aad: Vec<u8>,
}

impl std::fmt::Debug for OpenedFile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OpenedFile").field("suite", &self.suite).field("metadata", &self.metadata).finish_non_exhaustive()
    }
}

/// Read a locked file's head and metadata. `resolve` gives the identity for the file's site, and is asked only once the
/// header has been checked.
pub fn open_head<'i>(
    source: &dyn ByteSource,
    namespaces: &[Namespace],
    resolve: &mut dyn FnMut(&Namespace) -> Result<&'i Identity>,
) -> Result<OpenedFile> {
    // Two sites with one tag would leave open whose file it is.
    for (i, a) in namespaces.iter().enumerate() {
        for b in &namespaces[i + 1..] {
            if a.tag == b.tag && a.rp_id != b.rp_id {
                let tag = crate::bytes::hex(&a.tag);
                return Err(Error::new("namespace_tag_collision", format!("{} and {} share namespace tag {tag}", a.rp_id, b.rp_id)));
            }
        }
    }
    let head = read_up_to(source, 0, HEADER_LEN)?;
    if head.len() != HEADER_LEN {
        return Err(Error::new("truncated", "truncated header"));
    }
    let parsed = parse_header(&head)?;
    let namespace = namespaces.iter().find(|n| n.tag == parsed.tag).ok_or_else(|| {
        Error::new("wrong_namespace", format!("no configured namespace matches file tag {}", crate::bytes::hex(&parsed.tag)))
    })?;
    let mut identity_here = || -> Result<&'i Identity> {
        let identity = resolve(namespace)?;
        if identity.namespace.rp_id != namespace.rp_id {
            return Err(Error::bare("identity_namespace_mismatch"));
        }
        Ok(identity)
    };

    if parsed.suite == SUITE_SELF {
        let fixed = HEADER_LEN + SELF_SALT_LEN + 4;
        let start = read_up_to(source, 0, fixed)?;
        let mut r = Reader::new(&start);
        let aad = r.take(HEADER_LEN + SELF_SALT_LEN)?.to_vec();
        let salt = aad[HEADER_LEN..].try_into().expect("taken as header and salt");
        let identity = identity_here()?;
        let keys = self_keys(identity, &salt);
        let (metadata, payload_start) = read_metadata(source, &mut r, fixed, &keys.metadata, &aad)?;
        return Ok(OpenedFile {
            metadata,
            suite: SUITE_SELF,
            namespace: namespace.clone(),
            sender_pk: identity.static_pk,
            self_encrypted: true,
            payload_start,
            payload_key: keys.payload,
            aad,
        });
    }

    // Suite 0x01: HPKE in its Auth mode, used only to agree on keys.
    let fixed = HEADER_LEN + 2 * PK_LEN + 4;
    let start = read_up_to(source, 0, fixed)?;
    let mut r = Reader::new(&start);
    r.take(HEADER_LEN)?;
    let sender_pk: [u8; PK_LEN] = r.take(PK_LEN)?.try_into().expect("taken as 65 bytes");
    check_public_key(&sender_pk, "sender_pk")?;
    let enc = r.take(PK_LEN)?;
    check_public_key(enc, "hpke_enc")?;
    let identity = identity_here()?;
    let mut info = LABEL_HPKE_INFO.to_vec();
    info.extend_from_slice(&head);
    info.extend_from_slice(&sender_pk);
    info.extend_from_slice(&identity.static_pk);
    info.extend_from_slice(&namespace.rp_id_with_length());
    let keys = hpke_keys(identity, &sender_pk, enc, &info)?;
    let aad = start[..HEADER_LEN + 2 * PK_LEN].to_vec();
    let (metadata, payload_start) = read_metadata(source, &mut r, fixed, &keys.metadata, &aad)?;
    Ok(OpenedFile {
        metadata,
        suite: SUITE_HPKE,
        namespace: namespace.clone(),
        sender_pk,
        self_encrypted: sender_pk == identity.static_pk,
        payload_start,
        payload_key: keys.payload,
        aad,
    })
}

/// The keys of a file from someone, which only its recipient can work out, and only if it's from who it says.
fn hpke_keys(identity: &Identity, sender_pk: &[u8; PK_LEN], enc: &[u8], info: &[u8]) -> Result<FileKeys> {
    type Kem = hpke::kem::DhP256HkdfSha256;
    type Aead = hpke::aead::AesGcm256;
    type Kdf = hpke::kdf::HkdfSha256;
    let failed = |e: hpke::HpkeError| Error::new("hpke_setup_failed", format!("HPKE SetupAuthR failed: {e}"));
    let private = Zeroizing::new(<[u8; 32]>::from(identity.private_key.to_bytes()));
    let recipient = <Kem as hpke::Kem>::PrivateKey::from_bytes(private.as_ref()).map_err(failed)?;
    let sender = <Kem as hpke::Kem>::PublicKey::from_bytes(sender_pk).map_err(failed)?;
    let enc = <Kem as hpke::Kem>::EncappedKey::from_bytes(enc).map_err(failed)?;
    let context = hpke::setup_receiver::<Aead, Kdf, Kem>(&OpModeR::Auth(sender), &recipient, &enc, info).map_err(failed)?;
    let key = |label: &[u8]| -> Result<Aes256Gcm> {
        let mut out = Zeroizing::new([0u8; 32]);
        context.export(label, out.as_mut()).map_err(failed)?;
        Ok(cipher(&out))
    };
    Ok(FileKeys { payload: key(LABEL_PAYLOAD_KEY)?, metadata: key(LABEL_METADATA_KEY)? })
}

fn read_metadata(source: &dyn ByteSource, r: &mut Reader, fixed: usize, key: &Aes256Gcm, aad: &[u8]) -> Result<(Metadata, u64)> {
    let len = r.u32()?;
    if !(METADATA_CT_MIN..=METADATA_CT_MAX).contains(&len) {
        return Err(Error::new("metadata_ct_bounds", format!("metadata_ct_len {len} out of bounds")));
    }
    let mut sealed = read_up_to(source, fixed as u64, len as usize)?;
    if sealed.len() != len as usize {
        return Err(Error::new("truncated", "truncated file"));
    }
    let metadata = decode_metadata(open(key, METADATA_NONCE, aad, &mut sealed)?)?;
    Ok((metadata, fixed as u64 + u64::from(len)))
}

/// Decrypt what's in a locked file (SPEC 7.2 steps 14 to 17). Every chunk is checked before `write` gets it, but only
/// the end tells whether the file is all there, so nothing written is to be used before this has returned.
pub fn read_payload(source: &dyn ByteSource, opened: &OpenedFile, progress: Progress, write: Write) -> Result<()> {
    let total = source.size();
    let expected = opened.metadata.original_size;
    let mut at = opened.payload_start;
    if at > total {
        return Err(Error::new("truncated", "payload starts past the end of the file"));
    }
    let mut index = 0u64;
    let mut decrypted = 0u64;
    let mut buf = Zeroizing::new(vec![0u8; CHUNK_SIZE + TAG_LEN]);
    loop {
        let remaining = total - at;
        if remaining == 0 {
            return Err(Error::new("no_chunks", "no payload chunks (truncated before first chunk)"));
        }
        if remaining < TAG_LEN as u64 {
            return Err(Error::new("incomplete_chunk", "incomplete final chunk (< 16 bytes)"));
        }
        if index >= MAX_CHUNKS {
            return Err(Error::bare("chunk_overflow"));
        }
        let len = remaining.min((CHUNK_SIZE + TAG_LEN) as u64) as usize;
        if source.read_at(at, &mut buf[..len])? != len {
            return Err(Error::new("truncated", "short read (truncated or unstable source)"));
        }
        at += len as u64;
        let last = at >= total;
        let plaintext = open(&opened.payload_key, chunk_nonce(index, last), &opened.aad, &mut buf[..len])?;
        if last && plaintext.is_empty() && expected != 0 {
            return Err(Error::bare("empty_final_mismatch"));
        }
        decrypted += plaintext.len() as u64;
        if decrypted > expected {
            return Err(Error::bare("size_overrun"));
        }
        write(plaintext)?;
        progress(at)?;
        if last {
            break;
        }
        index += 1;
    }
    if decrypted != expected {
        return Err(Error::new("size_mismatch", format!("decrypted {decrypted} != original_plaintext_size {expected}")));
    }
    Ok(())
}

// What kind of file something is

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileKind {
    /// A FileKey file this app can open.
    Locked { suite: u8 },
    /// A FileKey file from a newer version, or a damaged one: the code says which check it failed.
    Unsupported(&'static str),
    /// A FileKey Vault package.
    VaultPackage,
    /// Named .filekey, but not of this format: made by the original FileKey (v1.filekey.app).
    LegacyV1,
    /// Not a FileKey file.
    Plain,
}

/// What a file is, from its first bytes (12 are enough) and its name.
pub fn classify(first_bytes: &[u8], filename: &str) -> FileKind {
    let head = &first_bytes[..first_bytes.len().min(HEADER_LEN)];
    match parse_header(head) {
        Ok(h) => FileKind::Locked { suite: h.suite },
        Err(e) if e.code == "bad_magic" || e.code == "header_length" => {
            if head.starts_with(&VAULT_MAGIC) {
                return FileKind::VaultPackage;
            }
            if !has_filekey_name(filename) {
                return FileKind::Plain;
            }
            // Cut short before the header's end, with as much of FKEY as it has (an empty file too): a damaged file of
            // this format. An original one is longer, and never starts that way.
            if e.code == "header_length" && MAGIC.starts_with(&head[..head.len().min(4)]) {
                return FileKind::Unsupported(e.code);
            }
            FileKind::LegacyV1
        }
        Err(e) => FileKind::Unsupported(e.code),
    }
}

/// Whether a name ends the way FileKey names what it locks: `.filekey`, or the original's `.shared_filekey`.
pub fn has_filekey_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.ends_with(".filekey") || lower.ends_with(".shared_filekey")
}
