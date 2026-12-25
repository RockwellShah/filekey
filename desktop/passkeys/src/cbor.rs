//! The CBOR that CTAP2 speaks (RFC 8949), and nothing more: integers, byte and text strings, arrays, maps, true, false and
//! null, in definite lengths.
//!
//! Requests are encoded the CTAP2 canonical way, which security keys require. Answers are read strictly enough to be safe (no
//! tags, floats or indefinite lengths, no key twice, a depth limit) and leniently where real keys differ: text with broken
//! UTF-8 (a user name a key cut short in the middle of a character) is read with replacements.

use filekey_core::files::names::display_name;
use filekey_core::{Error, Result};
use zeroize::Zeroize;

#[derive(Clone, Debug, PartialEq)]
pub enum Cbor {
    Int(i64),
    Bytes(Vec<u8>),
    Text(String),
    Array(Vec<Cbor>),
    /// In any order. Encoding sorts it.
    Map(Vec<(Cbor, Cbor)>),
    Bool(bool),
    Null,
}

impl From<i64> for Cbor {
    fn from(n: i64) -> Self {
        Self::Int(n)
    }
}

impl From<&str> for Cbor {
    fn from(text: &str) -> Self {
        Self::Text(text.to_owned())
    }
}

impl From<bool> for Cbor {
    fn from(on: bool) -> Self {
        Self::Bool(on)
    }
}

impl From<&[u8]> for Cbor {
    fn from(bytes: &[u8]) -> Self {
        Self::Bytes(bytes.to_vec())
    }
}

/// A map, from its keys and values.
macro_rules! map {
    ($($key:expr => $value:expr),* $(,)?) => {
        $crate::cbor::Cbor::Map(vec![$(($crate::cbor::Cbor::from($key), $crate::cbor::Cbor::from($value))),*])
    };
}
pub(crate) use map;

pub fn malformed() -> Error {
    Error::new("security_key_reply", "The security key sent an answer FileKey can't read")
}

impl Cbor {
    /// What a map has under `key`.
    pub fn get(&self, key: impl Into<Self>) -> Option<&Self> {
        let key = key.into();
        self.as_map()?.iter().find_map(|(k, v)| (*k == key).then_some(v))
    }

    /// Add to a map.
    pub fn insert(&mut self, key: impl Into<Self>, value: impl Into<Self>) {
        if let Self::Map(entries) = self {
            entries.push((key.into(), value.into()));
        }
    }

    pub fn as_int(&self) -> Option<i64> {
        if let Self::Int(n) = self { Some(*n) } else { None }
    }

    pub fn as_bytes(&self) -> Option<&[u8]> {
        if let Self::Bytes(bytes) = self { Some(bytes) } else { None }
    }

    pub fn as_text(&self) -> Option<&str> {
        if let Self::Text(text) = self { Some(text) } else { None }
    }

    pub fn as_array(&self) -> Option<&[Self]> {
        if let Self::Array(items) = self { Some(items) } else { None }
    }

    pub fn as_map(&self) -> Option<&[(Self, Self)]> {
        if let Self::Map(entries) = self { Some(entries) } else { None }
    }

    pub fn as_bool(&self) -> Option<bool> {
        if let Self::Bool(on) = self { Some(*on) } else { None }
    }

    /// Overwrite every byte string in it: an answer from a phone holds a passkey's key.
    pub fn wipe(&mut self) {
        match self {
            Self::Bytes(bytes) => bytes.zeroize(),
            Self::Array(items) => items.iter_mut().for_each(Self::wipe),
            Self::Map(entries) => entries.iter_mut().for_each(|(_, value)| value.wipe()),
            _ => {}
        }
    }

    /// What it's made of, for the log: its maps' keys, what's true or false, and of everything else only its kind and how long it is.
    pub fn outline(&self) -> String {
        let list = |parts: Vec<String>| parts.join(", ");
        match self {
            Self::Int(_) => "int".into(),
            Self::Bytes(bytes) => format!("{} bytes", bytes.len()),
            Self::Text(text) => format!("text of {}", text.len()),
            Self::Array(items) => format!("[{}]", list(items.iter().map(Self::outline).collect())),
            Self::Map(entries) => {
                let name = |key: &Self| match key {
                    Self::Int(n) => n.to_string(),
                    Self::Text(text) => display_name(text),
                    key => key.outline(),
                };
                format!("{{{}}}", list(entries.iter().map(|(key, value)| format!("{}: {}", name(key), value.outline())).collect()))
            }
            Self::Bool(on) => on.to_string(),
            Self::Null => "null".into(),
        }
    }

    // Encoding

    /// The canonical CTAP2 encoding: the shortest forms, and a map's keys in order.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::new();
        self.encode_to(&mut out);
        out
    }

    fn encode_to(&self, out: &mut Vec<u8>) {
        match self {
            Self::Int(n @ 0..) => head(0, *n as u64, out),
            Self::Int(n) => head(1, !*n as u64, out),
            Self::Bytes(bytes) => {
                head(2, bytes.len() as u64, out);
                out.extend_from_slice(bytes);
            }
            Self::Text(text) => {
                head(3, text.len() as u64, out);
                out.extend_from_slice(text.as_bytes());
            }
            Self::Array(items) => {
                head(4, items.len() as u64, out);
                items.iter().for_each(|item| item.encode_to(out));
            }
            Self::Map(entries) => {
                head(5, entries.len() as u64, out);
                // The lower major type first, then the shorter key, then byte by byte (CTAP 2.1, section 8).
                let mut entries: Vec<_> = entries.iter().map(|(key, value)| (key.encode(), value)).collect();
                entries.sort_by(|(a, _), (b, _)| (a[0] >> 5, a.len(), a).cmp(&(b[0] >> 5, b.len(), b)));
                for (key, value) in entries {
                    out.extend_from_slice(&key);
                    value.encode_to(out);
                }
            }
            Self::Bool(on) => out.push(if *on { 0xF5 } else { 0xF4 }),
            Self::Null => out.push(0xF6),
        }
    }

    // Decoding

    /// The one item that's all of `bytes`.
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let (item, used) = Self::decode_first(bytes)?;
        if used == bytes.len() { Ok(item) } else { Err(malformed()) }
    }

    /// The first item in `bytes`, and how long it is there. (Authenticator data has one inside it, with more after that.)
    pub fn decode_first(bytes: &[u8]) -> Result<(Self, usize)> {
        let mut reader = Reader { bytes, at: 0 };
        let item = reader.item(0)?;
        Ok((item, reader.at))
    }
}

/// A major type and its argument, in the shortest form.
fn head(major: u8, n: u64, out: &mut Vec<u8>) {
    let major = major << 5;
    let bytes = n.to_be_bytes();
    match n {
        0..=23 => out.push(major | n as u8),
        24..=0xFF => out.extend_from_slice(&[major | 24, n as u8]),
        0x100..=0xFFFF => {
            out.push(major | 25);
            out.extend_from_slice(&bytes[6..]);
        }
        0x1_0000..=0xFFFF_FFFF => {
            out.push(major | 26);
            out.extend_from_slice(&bytes[4..]);
        }
        _ => {
            out.push(major | 27);
            out.extend_from_slice(&bytes);
        }
    }
}

struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl Reader<'_> {
    const DEEPEST: usize = 16;

    fn take(&mut self, n: usize) -> Result<&[u8]> {
        let taken = self.at.checked_add(n).and_then(|end| self.bytes.get(self.at..end)).ok_or_else(malformed)?;
        self.at += n;
        Ok(taken)
    }

    /// The number after an item's first byte. (31, an indefinite length, and the reserved 28 to 30 are refused.)
    fn argument(&mut self, info: u8) -> Result<u64> {
        let len = match info {
            0..=23 => return Ok(info.into()),
            24..=27 => 1 << (info - 24),
            _ => return Err(malformed()),
        };
        Ok(self.take(len)?.iter().fold(0, |n, b| n << 8 | u64::from(*b)))
    }

    /// How long something is, or how many items it has. Each takes a byte at least, so it can't be more than there are left.
    fn length(&mut self, info: u8) -> Result<usize> {
        let n = self.argument(info)?;
        usize::try_from(n).ok().filter(|n| *n <= self.bytes.len() - self.at).ok_or_else(malformed)
    }

    fn item(&mut self, depth: usize) -> Result<Cbor> {
        if depth > Self::DEEPEST {
            return Err(malformed());
        }
        let first = self.take(1)?[0];
        let info = first & 0x1F;
        Ok(match first >> 5 {
            0 => Cbor::Int(i64::try_from(self.argument(info)?).map_err(|_| malformed())?),
            1 => Cbor::Int(!i64::try_from(self.argument(info)?).map_err(|_| malformed())?),
            2 => {
                let len = self.length(info)?;
                Cbor::Bytes(self.take(len)?.to_vec())
            }
            3 => {
                let len = self.length(info)?;
                Cbor::Text(String::from_utf8_lossy(self.take(len)?).into_owned())
            }
            4 => {
                let len = self.length(info)?;
                Cbor::Array((0..len).map(|_| self.item(depth + 1)).collect::<Result<_>>()?)
            }
            5 => {
                let mut entries: Vec<(Cbor, Cbor)> = Vec::new();
                for _ in 0..self.length(info)? {
                    let key = self.item(depth + 1)?;
                    if entries.iter().any(|(k, _)| *k == key) {
                        return Err(malformed());
                    }
                    entries.push((key, self.item(depth + 1)?));
                }
                Cbor::Map(entries)
            }
            7 => match info {
                20 => Cbor::Bool(false),
                21 => Cbor::Bool(true),
                22 => Cbor::Null,
                _ => return Err(malformed()), // floats, undefined and other simple values
            },
            _ => return Err(malformed()), // tags
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use filekey_core::{from_hex, hex};

    #[test]
    fn the_rfcs_examples_go_both_ways() {
        let empty = || Cbor::Array(vec![]);
        for (item, bytes) in [
            (Cbor::Int(0), "00"),
            (Cbor::Int(23), "17"),
            (Cbor::Int(24), "1818"),
            (Cbor::Int(100), "1864"),
            (Cbor::Int(1000), "1903e8"),
            (Cbor::Int(1_000_000), "1a000f4240"),
            (Cbor::Int(1_000_000_000_000), "1b000000e8d4a51000"),
            (Cbor::Int(-1), "20"),
            (Cbor::Int(-100), "3863"),
            (Cbor::Int(-1000), "3903e7"),
            (Cbor::from(""), "60"),
            (Cbor::from("IETF"), "6449455446"),
            (Cbor::Bytes(vec![1, 2, 3, 4]), "4401020304"),
            (empty(), "80"),
            (Cbor::Array(vec![1.into(), 2.into(), 3.into()]), "83010203"),
            (map! {}, "a0"),
            (map! {1 => 2, 3 => 4}, "a201020304"),
            (Cbor::Bool(true), "f5"),
            (Cbor::Bool(false), "f4"),
            (Cbor::Null, "f6"),
        ] {
            assert_eq!(hex(&item.encode()), bytes);
            assert_eq!(Cbor::decode(&from_hex(bytes).unwrap()).unwrap(), item);
        }
    }

    #[test]
    fn a_maps_keys_go_in_ctap2s_order() {
        let map = map! {"b" => 1, "a" => 2, 3 => 0, "aa" => 0, -1 => 0};
        assert_eq!(hex(&map.encode()), "a50300200061610261620162616100");
        assert_eq!(hex(&map! {24 => 0, -1 => 0}.encode()), "a21818002000", "the lower major type first, even when it's longer");
    }

    #[test]
    fn what_ctap2_doesnt_speak_is_refused() {
        // An indefinite length, a tag, a float, a key twice, an item cut short, bytes left over, and a huge length.
        for bad in ["5f4101ff", "c000", "f93c00", "a201020103", "4401", "0000", "9b00000000ffffffff", "9bffffffffffffffff", "", "1c"] {
            assert!(Cbor::decode(&from_hex(bad).unwrap()).is_err(), "{bad}");
        }
        let mut deep = vec![0x81; 40];
        deep.push(0);
        assert!(Cbor::decode(&deep).is_err());
    }

    #[test]
    fn broken_text_is_read() {
        assert_eq!(Cbor::decode(&from_hex("6261c3").unwrap()).unwrap(), Cbor::from("a\u{FFFD}"));
    }

    #[test]
    fn an_outline_has_no_values_in_it() {
        let answer = map! {
            1 => map! {"id" => &[7; 16][..]},
            4 => map! {"name" => "someone", "\u{202E}odd" => Cbor::Null},
            8 => map! {"prf" => map! {"enabled" => true, "results" => Cbor::Array(vec![5.into()])}},
        };
        let outline = "{1: {id: 16 bytes}, 4: {name: text of 7, odd: null}, 8: {prf: {enabled: true, results: [int]}}}";
        assert_eq!(answer.outline(), outline);
    }

    #[test]
    fn an_item_with_more_after_it_is_read() {
        assert_eq!(Cbor::decode_first(&from_hex("a1010200ff").unwrap()).unwrap(), (map! {1 => 2}, 3));
    }
}
