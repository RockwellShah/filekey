//! CTAP2's PIN/UV auth protocols one and two (CTAP 2.1, sections 6.5.6 and 6.5.7): a secret shared with the security key by
//! P-256 ECDH, then encrypt, decrypt and authenticate with it. The PIN, the PIN/UV auth token, and the hmac-secret salts and
//! outputs all travel this way. Version 1 is what keys made before CTAP 2.1 speak. Version 2 is preferred when a key has it.

use crate::cbor::{Cbor, map};
use crate::random;
use aes::Aes256;
use cbc::cipher::{Block, BlockModeDecrypt, BlockModeEncrypt, KeyIvInit};
use filekey_core::{Error, Result};
use hkdf::Hkdf;
use hmac::{Hmac, KeyInit, Mac};
use p256::elliptic_curve::Generate;
use p256::elliptic_curve::sec1::ToSec1Point;
use p256::{PublicKey, SecretKey};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Version {
    One = 1,
    Two = 2,
}

fn failed() -> Error {
    Error::new("security_key_crypto", "FileKey couldn't talk to the security key securely")
}

/// A secret shared with one security key.
pub struct Shared {
    pub version: Version,
    /// Version 1 has one key for both.
    hmac_key: Zeroizing<[u8; 32]>,
    aes_key: Zeroizing<[u8; 32]>,
}

impl Shared {
    /// FileKey's half of a key agreement, with a new key of its own. `peer` is the security key's, a COSE key. Gives
    /// FileKey's, to send back, and the shared secret.
    pub fn agree(version: Version, peer: &Cbor) -> Result<(Cbor, Self)> {
        let theirs = public_key(peer)?;
        let mine = SecretKey::try_generate_from_rng(&mut getrandom::SysRng).map_err(|_| failed())?;
        Ok((cose(&mine.public_key()), Self::between(version, &mine, &theirs)))
    }

    pub(crate) fn between(version: Version, mine: &SecretKey, theirs: &PublicKey) -> Self {
        let z = p256::ecdh::diffie_hellman(mine.to_nonzero_scalar(), theirs.as_affine());
        Self::from_z(version, z.raw_secret_bytes())
    }

    /// From the ECDH x-coordinate: its SHA-256, or two HKDF-SHA-256 keys with a salt of 32 zeros.
    fn from_z(version: Version, z: &[u8]) -> Self {
        let (mut hmac_key, mut aes_key) = (Zeroizing::new([0u8; 32]), Zeroizing::new([0u8; 32]));
        match version {
            Version::One => {
                hmac_key.copy_from_slice(&Zeroizing::new(<[u8; 32]>::from(Sha256::digest(z)))[..]);
                aes_key = hmac_key.clone();
            }
            Version::Two => {
                let kdf = Hkdf::<Sha256>::new(Some(&[0; 32]), z);
                kdf.expand(b"CTAP2 HMAC key", &mut hmac_key[..]).expect("32 bytes is a length HKDF has");
                kdf.expand(b"CTAP2 AES key", &mut aes_key[..]).expect("32 bytes is a length HKDF has");
            }
        }
        Self { version, hmac_key, aes_key }
    }

    /// AES-256-CBC with no padding: version 1 with an IV of zeros, version 2 with a random one in front.
    pub fn encrypt(&self, plain: &[u8]) -> Result<Vec<u8>> {
        let iv = if self.version == Version::Two { random::<16>()? } else { [0; 16] };
        let mut out = if self.version == Version::Two { iv.to_vec() } else { Vec::new() };
        let start = out.len();
        out.extend_from_slice(plain);
        let (blocks, rest) = Block::<Aes256>::slice_as_chunks_mut(&mut out[start..]);
        if !rest.is_empty() {
            return Err(failed());
        }
        cbc::Encryptor::<Aes256>::new((&*self.aes_key).into(), &iv.into()).encrypt_blocks(blocks);
        Ok(out)
    }

    pub fn decrypt(&self, sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
        let (iv, body) = match self.version {
            Version::One => ([0; 16], sealed),
            Version::Two => sealed.split_first_chunk().map(|(iv, body)| (*iv, body)).ok_or_else(failed)?,
        };
        let mut out = Zeroizing::new(body.to_vec());
        let (blocks, rest) = Block::<Aes256>::slice_as_chunks_mut(&mut out);
        if !rest.is_empty() {
            return Err(failed());
        }
        cbc::Decryptor::<Aes256>::new((&*self.aes_key).into(), &iv.into()).decrypt_blocks(blocks);
        Ok(out)
    }

    pub fn authenticate(&self, message: &[u8]) -> Vec<u8> {
        authenticate(self.version, &self.hmac_key[..], message)
    }
}

/// HMAC-SHA-256 of `message` with a shared secret's key, or a PIN/UV auth token: cut to 16 bytes in version 1.
pub fn authenticate(version: Version, key: &[u8], message: &[u8]) -> Vec<u8> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("HMAC takes a key of any length");
    mac.update(message);
    let mut out = mac.finalize().into_bytes().to_vec();
    if version == Version::One {
        out.truncate(16);
    }
    out
}

/// A P-256 public key as the COSE key CTAP2 sends, with the algorithm number it gives the platform's (-25, ECDH-ES with
/// HKDF-256) in both versions.
pub fn cose(key: &PublicKey) -> Cbor {
    let point = key.to_sec1_point(false);
    let (x, y) = (point.x().expect("it isn't compressed"), point.y().expect("it isn't compressed"));
    map! {1 => 2, 3 => -25, -1 => 1, -2 => &x[..], -3 => &y[..]}
}

/// A public key from its COSE form. The algorithm is fixed by the protocol, so a key that leaves it out works the same. One that
/// isn't on the curve is refused.
pub fn public_key(cose: &Cbor) -> Result<PublicKey> {
    let int = |key: i64| cose.get(key).map(Cbor::as_int);
    let part = |key: i64| cose.get(key).and_then(Cbor::as_bytes).filter(|part| part.len() == 32).ok_or_else(failed);
    if int(1) != Some(Some(2)) || int(-1) != Some(Some(1)) || int(3).is_some_and(|alg| alg != Some(-25)) {
        return Err(failed());
    }
    let point = [&[4][..], part(-2)?, part(-3)?].concat();
    PublicKey::from_sec1_bytes(&point).map_err(|_| failed())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::process::{Command, Stdio};

    /// OpenSSL's answer: an implementation that shares nothing with the ones used here. `None` without it.
    fn openssl(args: &[&str], input: &[u8]) -> Option<Vec<u8>> {
        let mut child =
            Command::new("openssl").args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().ok()?;
        child.stdin.take()?.write_all(input).ok()?;
        let out = child.wait_with_output().ok()?;
        assert!(out.status.success(), "{args:?}");
        Some(out.stdout)
    }

    fn hmac(key: &[u8], message: &[u8]) -> Option<Vec<u8>> {
        openssl(&["dgst", "-sha256", "-mac", "HMAC", "-macopt", &format!("hexkey:{}", filekey_core::hex(key)), "-binary"], message)
    }

    fn cbc(key: &[u8], iv: &[u8], plain: &[u8]) -> Option<Vec<u8>> {
        let (key, iv) = (filekey_core::hex(key), filekey_core::hex(iv));
        openssl(&["enc", "-aes-256-cbc", "-K", &key, "-iv", &iv, "-nopad"], plain)
    }

    #[test]
    fn openssl_agrees() {
        let z = random::<32>().unwrap();
        let Some(digest) = openssl(&["dgst", "-sha256", "-binary"], &z) else { return };
        let (one, two) = (Shared::from_z(Version::One, &z), Shared::from_z(Version::Two, &z));
        assert_eq!((&one.hmac_key[..], &one.aes_key[..]), (&digest[..], &digest[..]));
        // HKDF by hand: extract with 32 zeros, then a block for each label.
        let prk = hmac(&[0; 32], &z).unwrap();
        assert_eq!(two.hmac_key[..], hmac(&prk, b"CTAP2 HMAC key\x01").unwrap());
        assert_eq!(two.aes_key[..], hmac(&prk, b"CTAP2 AES key\x01").unwrap());

        let plain = random::<64>().unwrap();
        assert_eq!(one.encrypt(&plain).unwrap(), cbc(&digest, &[0; 16], &plain).unwrap());
        let sealed = two.encrypt(&plain).unwrap();
        assert_eq!(sealed.len(), 80);
        assert_eq!(sealed[16..], cbc(&two.aes_key[..], &sealed[..16], &plain).unwrap());

        let message = b"clientDataHash";
        assert_eq!(one.authenticate(message), hmac(&digest, message).unwrap()[..16]);
        assert_eq!(two.authenticate(message), hmac(&two.hmac_key[..], message).unwrap());
    }

    #[test]
    fn both_sides_share_one_secret() {
        for version in [Version::One, Version::Two] {
            let theirs = SecretKey::try_generate_from_rng(&mut getrandom::SysRng).unwrap();
            let (mine, shared) = Shared::agree(version, &cose(&theirs.public_key())).unwrap();
            let other = Shared::between(version, &theirs, &public_key(&mine).unwrap());
            let plain = [7u8; 32];
            assert_eq!(other.decrypt(&shared.encrypt(&plain).unwrap()).unwrap()[..], plain);
            assert_eq!(shared.decrypt(&other.encrypt(&plain).unwrap()).unwrap()[..], plain);
            assert_eq!(shared.authenticate(b"x"), other.authenticate(b"x"));
            assert_ne!(shared.encrypt(&plain).unwrap(), plain);
            for cut in [1, 15, 17] {
                assert!(shared.decrypt(&[0; 64][..cut]).is_err());
                assert!(shared.encrypt(&[0; 64][..cut]).is_err());
            }
        }
    }

    #[test]
    fn a_key_goes_as_cose_and_one_off_the_curve_is_refused() {
        let key = SecretKey::try_generate_from_rng(&mut getrandom::SysRng).unwrap().public_key();
        let sent = cose(&key);
        assert_eq!((sent.get(1), sent.get(3), sent.get(-1)), (Some(&Cbor::Int(2)), Some(&Cbor::Int(-25)), Some(&Cbor::Int(1))));
        assert_eq!(public_key(&sent).unwrap(), key);
        let without = |skip: i64| Cbor::Map(sent.as_map().unwrap().iter().filter(|(k, _)| *k != Cbor::Int(skip)).cloned().collect());
        assert_eq!(public_key(&without(3)).unwrap(), key, "with no algorithm named");
        let with = |key: i64, value: Cbor| {
            let mut changed = without(key);
            changed.insert(key, value);
            public_key(&changed)
        };
        assert!(with(-3, Cbor::Bytes(vec![7; 32])).is_err(), "off the curve");
        assert!(with(-3, Cbor::Bytes(vec![7; 31])).is_err());
        assert!(with(3, Cbor::Int(-7)).is_err());
        assert!(with(-1, Cbor::Int(2)).is_err());
        assert!(public_key(&without(-2)).is_err());
    }
}
