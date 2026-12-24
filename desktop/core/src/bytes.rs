//! Bytes: hex, UTF-8 as JavaScript reads it, hashing, reading a buffer from its start, and the inputs FileKey reads.

use crate::error::{Error, Result};
use sha2::{Digest, Sha256};

pub fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(2 * bytes.len());
    for b in bytes {
        out.push(char::from(DIGITS[usize::from(b >> 4)]));
        out.push(char::from(DIGITS[usize::from(b & 15)]));
    }
    out
}

/// Strict hex: an even number of digits and nothing else.
pub fn from_hex(text: &str) -> Option<Vec<u8>> {
    let digits = text.as_bytes();
    if !digits.len().is_multiple_of(2) {
        return None;
    }
    digits
        .chunks_exact(2)
        .map(|pair| {
            let hi = char::from(pair[0]).to_digit(16)?;
            let lo = char::from(pair[1]).to_digit(16)?;
            Some((hi << 4 | lo) as u8)
        })
        .collect()
}

pub fn sha256(bytes: &[u8]) -> [u8; 32] {
    Sha256::digest(bytes).into()
}

pub(crate) fn random<const N: usize>() -> Result<[u8; N]> {
    let mut out = [0u8; N];
    getrandom::fill(&mut out).map_err(|e| Error::new("rng_failed", format!("the system gave no random bytes: {e}")))?;
    Ok(out)
}

/// UTF-8 as `new TextDecoder("utf-8", { fatal: true })` reads it, which filekey.app's code does: anything malformed is
/// refused, and one byte order mark at the start is dropped.
pub(crate) fn decode_utf8_strict(bytes: &[u8]) -> Option<&str> {
    std::str::from_utf8(bytes.strip_prefix(b"\xEF\xBB\xBF").unwrap_or(bytes)).ok()
}

/// Takes a buffer from its start, a piece at a time.
pub(crate) struct Reader<'a> {
    left: &'a [u8],
}

impl<'a> Reader<'a> {
    pub fn new(bytes: &'a [u8]) -> Self {
        Self { left: bytes }
    }

    pub fn remaining(&self) -> usize {
        self.left.len()
    }

    pub fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        let (head, rest) = self.left.split_at_checked(n).ok_or_else(|| Error::new("truncated", "unexpected end of input"))?;
        self.left = rest;
        Ok(head)
    }

    fn array<const N: usize>(&mut self) -> Result<[u8; N]> {
        Ok(self.take(N)?.try_into().expect("take gives as many bytes as asked for"))
    }

    pub fn u8(&mut self) -> Result<u8> {
        Ok(self.array::<1>()?[0])
    }

    pub fn u16(&mut self) -> Result<u16> {
        self.array().map(u16::from_be_bytes)
    }

    pub fn u32(&mut self) -> Result<u32> {
        self.array().map(u32::from_be_bytes)
    }

    pub fn u64(&mut self) -> Result<u64> {
        self.array().map(u64::from_be_bytes)
    }
}

/// Something FileKey reads from any place in it. Its size is fixed when it's opened: reads never go past it, even when
/// it grows afterwards.
pub trait ByteSource {
    fn size(&self) -> u64;

    /// Fill `buf` from `offset` on. Gives how many bytes it could: fewer than asked only at the source's end.
    fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize>;
}

/// Bytes in memory.
pub struct MemorySource<'a>(pub &'a [u8]);

impl ByteSource for MemorySource<'_> {
    fn size(&self) -> u64 {
        self.0.len() as u64
    }

    fn read_at(&self, offset: u64, buf: &mut [u8]) -> Result<usize> {
        let start = usize::try_from(offset).unwrap_or(usize::MAX).min(self.0.len());
        let n = buf.len().min(self.0.len() - start);
        buf[..n].copy_from_slice(&self.0[start..start + n]);
        Ok(n)
    }
}

/// `count` bytes from `offset`, or as many as there are.
pub(crate) fn read_up_to(source: &dyn ByteSource, offset: u64, count: usize) -> Result<Vec<u8>> {
    let mut out = vec![0u8; count];
    let n = source.read_at(offset, &mut out)?;
    out.truncate(n);
    Ok(out)
}
