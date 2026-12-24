//! The shared test vectors (`reference/test/vectors.json`), which filekey.app's code makes and the Mac app is held to as
//! well.

use filekey_core::format::{
    Identity, Metadata, Namespace, SUITE_HPKE, SUITE_SELF, open_head, prf_input, read_payload, self_encrypt_with_salt,
};
use filekey_core::{ByteSource, Error, MemorySource, from_hex, hex, recovery, sha256};
use serde_json::Value;

fn vectors() -> Value {
    let path = concat!(env!("CARGO_MANIFEST_DIR"), "/../../reference/test/vectors.json");
    serde_json::from_str(&std::fs::read_to_string(path).expect("the shared vectors are in reference/test")).unwrap()
}

fn text<'a>(v: &'a Value, key: &str) -> &'a str {
    v[key].as_str().unwrap_or_else(|| panic!("the vectors have no {key}"))
}

fn identity(v: &Value) -> Identity {
    let prf: [u8; 32] = from_hex(text(v, "prf_secret")).unwrap().try_into().unwrap();
    Identity::from_prf(&prf, &Namespace::filekey_app()).unwrap()
}

fn open(file: &[u8], who: &Identity) -> Result<(Vec<u8>, Metadata, u8, bool), Error> {
    let source = MemorySource(file);
    let opened = open_head(&source, &[Namespace::filekey_app()], &mut |_| Ok(who))?;
    let mut out = Vec::new();
    read_payload(&source, &opened, &mut |_| Ok(()), &mut |chunk| {
        out.extend_from_slice(chunk);
        Ok(())
    })?;
    Ok((out, opened.metadata, opened.suite, opened.self_encrypted))
}

#[test]
fn the_prf_input_is_filekeys() {
    assert_eq!(hex(&prf_input()), "9c45e12ce9eb721da65daf69856a23a007befa939e9e8b8a83cd91a860815a18");
}

#[test]
fn a_passkeys_answer_gives_the_same_identity() {
    let v = vectors();
    let ids = &v["identity"];
    let site = Namespace::new(text(ids, "canonical_rp_id")).unwrap();
    assert_eq!(hex(&site.tag()), text(ids, "namespace_tag"));
    for role in ["sender", "recipient"] {
        let id = identity(&ids[role]);
        assert_eq!(hex(id.static_pk()), text(&ids[role], "static_pk"));
        assert_eq!(id.fingerprint().words, text(&ids[role], "fingerprint"));
    }
    let sender = &ids["sender"];
    let id = identity(sender);
    assert_eq!(id.fingerprint().hex, text(sender, "fingerprint_hex"));
    assert_eq!(id.fingerprint().code(), "B29F 9A14");
}

#[test]
fn recovery_codes_match_both_ways() {
    let v = vectors();
    let sender = &v["identity"]["sender"];
    let id = identity(sender);
    let (words, code) = (text(sender, "recovery_bip39"), text(sender, "recovery_bech32m"));
    assert_eq!(id.recovery_words().as_str(), words);
    assert_eq!(id.recovery_code().as_str(), code);

    let site = Namespace::filekey_app();
    let from_words = recovery::from_words(words).unwrap();
    assert_eq!(hex(from_words.as_ref()), text(sender, "master_prk"));
    let (from_code, named) = recovery::from_code(code, std::slice::from_ref(&site)).unwrap();
    assert_eq!((from_code.as_ref(), &named), (from_words.as_ref(), &site));
    assert!(Identity::from_master_prk(&from_words, &site).unwrap().is(&id));
}

#[test]
fn files_from_filekey_app_open() {
    let v = vectors();
    let (sender, recipient) = (identity(&v["identity"]["sender"]), identity(&v["identity"]["recipient"]));
    let files = v["files"].as_array().unwrap();
    assert!(!files.is_empty());
    for file in files {
        let name = text(file, "name");
        let Some(bytes) = file.get("file_hex").and_then(Value::as_str) else { continue };
        let bytes = from_hex(bytes).unwrap();
        assert_eq!(hex(&sha256(&bytes)), text(file, "file_sha256"), "{name}");
        let yours = file["self_encrypted"].as_bool().unwrap();
        let (who, other) = if yours { (&sender, &recipient) } else { (&recipient, &sender) };
        let (plaintext, metadata, suite, self_encrypted) = open(&bytes, who).unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!(plaintext.len() as u64, file["plaintext_size"].as_u64().unwrap(), "{name}");
        assert_eq!(metadata.original_size, plaintext.len() as u64, "{name}");
        assert_eq!(&hex(&sha256(&plaintext))[..16], text(file, "plaintext_sha256_prefix"), "{name}");
        assert_eq!((suite, self_encrypted), (SUITE_HPKE, yours), "{name}");
        assert!(open(&bytes, other).is_err(), "{name} opens with someone else's key");
    }
}

/// Every way the vectors say to damage a file, each of which has to be refused, with filekey.app's code where it's one.
#[test]
fn damaged_files_are_refused() {
    let v = vectors();
    let sender = identity(&v["identity"]["sender"]);
    let file = v["files"].as_array().unwrap().iter().find(|f| f["name"] == "sub-chunk-self").unwrap();
    let good = from_hex(text(file, "file_hex")).unwrap();
    assert!(open(&good, &sender).is_ok());
    let changed = |at: usize| {
        let mut bytes = good.clone();
        bytes[at] ^= 0x01;
        open(&bytes, &sender).unwrap_err().code
    };
    assert_eq!(changed(good.len() - 1), "auth_failed");
    assert_eq!(changed(good.len() - 20), "auth_failed");
    assert_eq!(changed(8), "wrong_namespace");
    assert_eq!(changed(0), "bad_magic");
    assert_eq!(changed(4), "format_version");
    assert_eq!(changed(6), "flags_nonzero");
    assert_eq!(changed(7), "reserved_nonzero");
    for len in 0..good.len() {
        assert!(open(&good[..len], &sender).is_err(), "cut short at {len} bytes, it still opens");
    }
    let mut longer = good.clone();
    longer.push(0);
    assert!(open(&longer, &sender).is_err());
}

#[test]
fn what_you_lock_yourself_opens_again() {
    let v = vectors();
    let (sender, recipient) = (identity(&v["identity"]["sender"]), identity(&v["identity"]["recipient"]));
    for size in [0usize, 1, 100, 65_535, 65_536, 65_537, 3 * 65_536, 200_001] {
        let plaintext: Vec<u8> = (0..size).map(|i| (i * 31 + 7) as u8).collect();
        let metadata = Metadata {
            filename: "résumé.pdf".into(),
            mime_type: "application/pdf".into(),
            created_at_unix_ms: 1_700_000_000_000,
            extras: vec![("app.filekey.test".into(), b"value".to_vec())],
            ..Metadata::default()
        };
        let lock = |salt: [u8; 32]| {
            let mut out = Vec::new();
            let mut heard = Vec::new();
            self_encrypt_with_salt(
                &sender,
                &MemorySource(&plaintext),
                &metadata,
                salt,
                &mut |done| {
                    heard.push(done);
                    Ok(())
                },
                &mut |bytes| {
                    out.extend_from_slice(bytes);
                    Ok(())
                },
            )
            .unwrap();
            assert_eq!(heard.last(), Some(&(size as u64)));
            out
        };
        let locked = lock([7; 32]);
        assert_eq!(locked, lock([7; 32]), "the same salt gives the same bytes");
        assert_ne!(locked, lock([8; 32]));
        let (back, read, suite, yours) = open(&locked, &sender).unwrap();
        assert_eq!((back.as_slice(), suite, yours), (plaintext.as_slice(), SUITE_SELF, true), "{size} bytes");
        assert_eq!(read, Metadata { original_size: size as u64, ..metadata.clone() });
        assert_eq!(open(&locked, &recipient).unwrap_err().code, "auth_failed");
    }
}

/// A source that turns out shorter than it said, as a file cut short while it's read is.
struct Shrinking;

impl ByteSource for Shrinking {
    fn size(&self) -> u64 {
        100_000
    }
    fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize, Error> {
        Ok(buf.len().min(70_000usize.saturating_sub(offset as usize)))
    }
}

#[test]
fn a_source_that_got_shorter_is_refused() {
    let v = vectors();
    let sender = identity(&v["identity"]["sender"]);
    let result = self_encrypt_with_salt(&sender, &Shrinking, &Metadata::default(), [1; 32], &mut |_| Ok(()), &mut |_| Ok(()));
    assert_eq!(result.unwrap_err().code, "source_short_read");
}
