//! Recovery codes (SPEC 4.6): what a passkey's keys are made from, written as 24 BIP39 words or as a Bech32m code
//! ("fkeyrec1…") that also names its site. The checks, their order and their error codes are filekey.app's
//! (`reference/src/recovery.ts`).
//!
//! A recovery code opens every file its passkey can, so copies made here are wiped once used.

use crate::bytes::{hex, sha256};
use crate::error::{Error, Result};
use crate::format::{Identity, Namespace, eleven_bits};
use crate::wordlist::BIP39_ENGLISH;
use unicode_normalization::UnicodeNormalization;
use unicode_properties::{GeneralCategory, UnicodeGeneralCategory};
use zeroize::Zeroizing;

/// What a recovery code holds.
pub type MasterPrk = Zeroizing<[u8; 32]>;

pub const HRP: &str = "fkeyrec";
const REC_VERSION: u8 = 0x01;
/// The longest Bech32m text filekey.app looks at.
const BECH32_LIMIT: usize = 1023;
const BECH32M: u32 = 0x2bc8_30a3;
const CHARSET: &[u8; 32] = b"qpzry9x8gf2tvdw0s3jn54khce6mua7l";
/// How many characters a fkeyrec1… code has: the prefix and its 1, 60 for what it holds, 6 for the checksum.
pub const CODE_LEN: usize = 74;

// 24 words (SPEC 4.6.2)

/// The 24 words, with one space between them.
pub fn to_words(master_prk: &[u8; 32]) -> Zeroizing<String> {
    // The 256 bits and the first 8 of their hash: 264 bits, 24 groups of 11.
    let mut bits = Zeroizing::new([0u8; 33]);
    bits[..32].copy_from_slice(master_prk);
    bits[32] = sha256(master_prk)[0];
    let mut out = Zeroizing::new(String::with_capacity(24 * 9));
    for k in 0..24 {
        if k > 0 {
            out.push(' ');
        }
        out.push_str(BIP39_ENGLISH[eleven_bits(bits.as_ref(), k)]);
    }
    out
}

/// 24 words back to what they hold: exactly 24, each in the list (compared after NFKD, and only in lowercase), with a
/// checksum that fits. They name no site.
pub fn from_words(phrase: &str) -> Result<MasterPrk> {
    let words: Vec<Zeroizing<String>> = js_words(phrase).map(|w| Zeroizing::new(w.nfkd().collect())).collect();
    // Text with nothing in it counts as one empty word, as it does in JavaScript.
    if words.len() != 24 {
        let count = words.len().max(1);
        return Err(Error::new("bip39_word_count", format!("unsupported recovery phrase length {count} (must be 24 words)")));
    }
    let mut bits = Zeroizing::new([0u8; 33]);
    for (k, word) in words.iter().enumerate() {
        let index = word_index(word).ok_or_else(|| {
            Error::new("bip39_invalid", format!("invalid BIP39 recovery phrase: word {} isn't in the BIP39 English list", k + 1))
        })?;
        for j in (0..11).filter(|j| index >> (10 - j) & 1 == 1) {
            let at = 11 * k + j;
            bits[at / 8] |= 0x80 >> (at % 8);
        }
    }
    let mut out = MasterPrk::default();
    out.copy_from_slice(&bits[..32]);
    if sha256(out.as_ref())[0] != bits[32] {
        return Err(Error::new("bip39_invalid", "invalid BIP39 recovery phrase: the checksum doesn't match"));
    }
    Ok(out)
}

/// Whether `word` is one of the 2048, exactly as written.
pub fn is_word(word: &str) -> bool {
    word_index(word).is_some()
}

fn word_index(word: &str) -> Option<usize> {
    BIP39_ENGLISH.binary_search(&word).ok()
}

// A code that names its site (SPEC 4.6.3)

/// "fkeyrec1" and 66 characters more.
pub fn to_code(master_prk: &[u8; 32], namespace: &Namespace) -> Zeroizing<String> {
    let mut payload = Zeroizing::new([0u8; 37]);
    payload[0] = REC_VERSION;
    payload[1..5].copy_from_slice(&namespace.tag());
    payload[5..].copy_from_slice(master_prk);
    bech32m_encode(HRP, &to_fives(payload.as_ref()))
}

/// A code back to what it holds, and which of `namespaces` it's for.
pub fn from_code(code: &str, namespaces: &[Namespace]) -> Result<(MasterPrk, Namespace)> {
    let (prefix, fives) = bech32m_decode(code).ok_or_else(|| Error::new("bech32m_decode", "recovery code is not valid Bech32m"))?;
    if prefix != HRP {
        return Err(Error::new("wrong_hrp", format!("recovery HRP \"{prefix}\" != \"{HRP}\"")));
    }
    let payload = from_fives(&fives).ok_or_else(|| Error::new("bech32m_decode", "recovery payload is not valid Bech32m data"))?;
    if payload.len() != 37 {
        return Err(Error::new("payload_length", format!("recovery payload length {} != 37", payload.len())));
    }
    if payload[0] != REC_VERSION {
        return Err(Error::new("rec_version", format!("unsupported rec_version 0x{:x}", payload[0])));
    }
    let namespace = namespaces.iter().find(|n| n.tag() == payload[1..5]).ok_or_else(|| {
        Error::new("wrong_namespace", format!("recovery code is for a namespace not configured (tag 0x{})", hex(&payload[1..5])))
    })?;
    let mut out = MasterPrk::default();
    out.copy_from_slice(&payload[5..]);
    Ok((out, namespace.clone()))
}

/// Either form: text that starts with "fkeyrec1" (in any case) is a code, 12 words or more are words (and then have to
/// be 24), and anything else is refused. Words name no site.
pub fn decode(input: &str, namespaces: &[Namespace]) -> Result<(MasterPrk, Option<Namespace>)> {
    let trimmed = input.trim_matches(is_js_whitespace);
    if trimmed.get(..HRP.len() + 1).is_some_and(|start| start.eq_ignore_ascii_case("fkeyrec1")) {
        let (master_prk, namespace) = from_code(trimmed, namespaces)?;
        return Ok((master_prk, Some(namespace)));
    }
    if js_words(trimmed).count() >= 12 {
        return Ok((from_words(trimmed)?, None));
    }
    Err(Error::new("unknown_recovery_format", "unsupported recovery code format (expected 24-word BIP39 or fkeyrec1… Bech32m)"))
}

/// Whitespace as JavaScript has it. Rust's own idea of it leaves out the byte order mark, and has U+0085.
fn is_js_whitespace(c: char) -> bool {
    matches!(c, '\u{9}'..='\u{D}' | ' ' | '\u{A0}' | '\u{1680}' | '\u{2000}'..='\u{200A}' | '\u{2028}' | '\u{2029}'
        | '\u{202F}' | '\u{205F}' | '\u{3000}' | '\u{FEFF}')
}

fn js_words(text: &str) -> impl Iterator<Item = &str> {
    text.split(is_js_whitespace).filter(|w| !w.is_empty())
}

// Typed or pasted in

/// How a recovery code that's being typed or pasted in stands. It never names a word, so it can go in a log.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EntryState {
    /// Nothing yet.
    Empty,
    /// Fewer than 24 words, each in the list. The last one may not be finished.
    Words(usize),
    /// This word, counting from 1, isn't in the list.
    UnknownWord(usize),
    /// More than 24 words.
    TooMany(usize),
    /// 24 words from the list that don't go together: one is mistyped, or out of place.
    Checksum,
    /// The same, but the text ends inside a word that a longer one starts with ("gas" on the way to "gasp"), so the
    /// typing may just not be done.
    ChecksumTyping,
    /// A fkeyrec1… code on its way, and how many characters it has so far.
    CodeLength(usize),
    /// A fkeyrec1… code with a character mistyped, or not a FileKey recovery code at all.
    CodeInvalid,
    /// A fkeyrec1… code for another FileKey site.
    WrongSite,
    /// A fkeyrec1… code from a newer FileKey.
    NewerVersion,
    /// A whole recovery code.
    Valid,
}

impl EntryState {
    /// A short code for the log.
    pub fn tag(self) -> String {
        match self {
            Self::Empty => "empty".into(),
            Self::Words(n) => format!("words-{n}"),
            Self::UnknownWord(n) => format!("unknown-word-{n}"),
            Self::TooMany(n) => format!("too-many-{n}"),
            Self::Checksum => "checksum".into(),
            Self::ChecksumTyping => "checksum-typing".into(),
            Self::CodeLength(n) => format!("code-length-{n}"),
            Self::CodeInvalid => "code-invalid".into(),
            Self::WrongSite => "wrong-site".into(),
            Self::NewerVersion => "newer-version".into(),
            Self::Valid => "valid".into(),
        }
    }
}

pub struct Entry {
    pub state: EntryState,
    /// What the code holds, once it's whole.
    pub master_prk: Option<MasterPrk>,
    /// The site a fkeyrec1… code names. Words name none.
    pub namespace: Option<Namespace>,
}

impl From<EntryState> for Entry {
    fn from(state: EntryState) -> Self {
        Self { state, master_prk: None, namespace: None }
    }
}

/// What `text` holds so far. How it's written doesn't matter: any case, full-width letters, numbers and punctuation
/// between the words (a list pasted as "1. abandon 2. ability…"), spaces, line breaks and invisible characters inside a
/// fkeyrec1… code. What's left still has to pass every check `decode` makes.
pub fn entry(text: &str, namespaces: &[Namespace]) -> Entry {
    let lower = Zeroizing::new(text.nfkd().collect::<String>().to_lowercase());
    // No BIP39 word starts with "fk", so that's a fkeyrec1… code on its way.
    let compact: Zeroizing<String> = Zeroizing::new(
        lower
            .chars()
            .filter(|c| !c.is_whitespace() && !is_js_whitespace(*c) && c.general_category() != GeneralCategory::Format)
            .collect(),
    );
    if compact.starts_with("fk") {
        let len = compact.chars().count();
        if len < CODE_LEN {
            return EntryState::CodeLength(len).into();
        }
        return match from_code(&compact, namespaces) {
            Ok((master_prk, namespace)) => {
                Entry { state: EntryState::Valid, master_prk: Some(master_prk), namespace: Some(namespace) }
            }
            Err(e) => match e.code {
                "wrong_namespace" => EntryState::WrongSite.into(),
                "rec_version" => EntryState::NewerVersion.into(),
                _ => EntryState::CodeInvalid.into(),
            },
        };
    }
    // Every word in the list is plain lowercase letters, so anything else is between words.
    let words: Vec<&str> = lower.split(|c: char| !c.is_ascii_lowercase()).filter(|w| !w.is_empty()).collect();
    let Some(last) = words.last() else { return EntryState::Empty.into() };
    // Text that ends inside a word may not be finished.
    let typing = lower.ends_with(|c: char| c.is_ascii_lowercase());
    let starts_longer = |word: &str| BIP39_ENGLISH.iter().any(|w| w.len() > word.len() && w.starts_with(word));
    let partial = typing && !is_word(last) && starts_longer(last);
    let whole = words.len() - usize::from(partial);
    if let Some(bad) = words[..whole].iter().position(|w| !is_word(w)) {
        return EntryState::UnknownWord(bad + 1).into();
    }
    if words.len() > 24 {
        return EntryState::TooMany(words.len()).into();
    }
    if whole < 24 {
        return EntryState::Words(whole).into();
    }
    match from_words(&Zeroizing::new(words.join(" "))) {
        Ok(master_prk) => Entry { state: EntryState::Valid, master_prk: Some(master_prk), namespace: None },
        Err(_) if typing && starts_longer(last) => EntryState::ChecksumTyping.into(),
        Err(_) => EntryState::Checksum.into(),
    }
}

// Bech32m (BIP-350)

fn polymod(values: impl Iterator<Item = u8>) -> u32 {
    const GENERATOR: [u32; 5] = [0x3b6a_57b2, 0x2650_8e6d, 0x1ea1_19fa, 0x3d42_33dd, 0x2a14_62b3];
    values.fold(1, |check: u32, v| {
        let top = check >> 25;
        let next = (check & 0x1ff_ffff) << 5 ^ u32::from(v);
        (0..5).filter(|i| top >> i & 1 == 1).fold(next, |c, i| c ^ GENERATOR[i])
    })
}

/// The prefix, as the checksum counts it.
fn expanded(prefix: &str) -> impl Iterator<Item = u8> + '_ {
    prefix.bytes().map(|b| b >> 5).chain([0]).chain(prefix.bytes().map(|b| b & 31))
}

fn bech32m_encode(prefix: &str, fives: &[u8]) -> Zeroizing<String> {
    let check = polymod(expanded(prefix).chain(fives.iter().copied()).chain([0; 6])) ^ BECH32M;
    let mut out = Zeroizing::new(String::with_capacity(prefix.len() + 1 + fives.len() + 6));
    out.push_str(prefix);
    out.push('1');
    for five in fives.iter().copied().chain((0..6).map(|i| (check >> (5 * (5 - i)) & 31) as u8)) {
        out.push(char::from(CHARSET[usize::from(five)]));
    }
    out
}

/// The prefix, and the 5-bit values without their checksum. None for anything that isn't Bech32m: too long or short,
/// mixed case, no prefix, a character that isn't in the alphabet, or a checksum that doesn't fit.
fn bech32m_decode(text: &str) -> Option<(String, Zeroizing<Vec<u8>>)> {
    if !(8..=BECH32_LIMIT).contains(&text.encode_utf16().count()) {
        return None;
    }
    let lower = Zeroizing::new(text.to_lowercase());
    if text != lower.as_str() && text != text.to_uppercase() {
        return None;
    }
    let (prefix, data) = lower.rsplit_once('1')?;
    if prefix.is_empty() || data.len() < 6 || !prefix.bytes().all(|b| (33..=126).contains(&b)) {
        return None;
    }
    let mut fives = Zeroizing::new(Vec::with_capacity(data.len()));
    for c in data.bytes() {
        fives.push(CHARSET.iter().position(|x| *x == c)? as u8);
    }
    if polymod(expanded(prefix).chain(fives.iter().copied())) != BECH32M {
        return None;
    }
    let len = fives.len() - 6;
    fives.truncate(len);
    Some((prefix.to_owned(), fives))
}

/// Bytes as 5-bit values, the last one filled up with zero bits.
fn to_fives(bytes: &[u8]) -> Zeroizing<Vec<u8>> {
    let mut out = Zeroizing::new(Vec::with_capacity((bytes.len() * 8).div_ceil(5)));
    let (mut held, mut bits) = (0u32, 0);
    for b in bytes {
        held = (held << 8 | u32::from(*b)) & 0x1fff;
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            out.push((held >> bits & 31) as u8);
        }
    }
    if bits > 0 {
        out.push((held << (5 - bits) & 31) as u8);
    }
    out
}

/// 5-bit values back to bytes. None when what's left over is 5 bits or more, or isn't zero.
fn from_fives(fives: &[u8]) -> Option<Zeroizing<Vec<u8>>> {
    let mut out = Zeroizing::new(Vec::with_capacity(fives.len() * 5 / 8));
    let (mut held, mut bits) = (0u32, 0);
    for five in fives {
        held = (held << 5 | u32::from(*five)) & 0xfff;
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push((held >> bits & 0xff) as u8);
        }
    }
    (bits < 5 && held & ((1 << bits) - 1) == 0).then_some(out)
}

impl Identity {
    /// This identity's recovery code as 24 words, the form filekey.app shows.
    pub fn recovery_words(&self) -> Zeroizing<String> {
        to_words(self.master_prk())
    }

    /// The form that names its site.
    pub fn recovery_code(&self) -> Zeroizing<String> {
        to_code(self.master_prk(), self.namespace())
    }
}
