//! filekey.app passkeys for a desktop app, and the key each gives FileKey (WebAuthn's PRF).
//!
//! On Windows it's Windows' own passkey window that asks: it has Windows Hello, phones and security keys. Linux has none, so
//! there FileKey asks a USB security key and a phone itself, the way Chrome does.
//!
//! Every way gives the same key for the same passkey, and it's the one filekey.app and the Mac app get.

// How security keys talk. On Windows only the software key for tests does, with some of each of these.
#[cfg(any(target_os = "linux", feature = "soft-key"))]
#[cfg_attr(windows, allow(dead_code))]
mod cbor;
#[cfg(any(target_os = "linux", feature = "soft-key"))]
#[cfg_attr(windows, allow(dead_code))]
mod ctap2;
#[cfg(any(target_os = "linux", feature = "soft-key"))]
#[cfg_attr(windows, allow(dead_code))]
mod ctaphid;
#[cfg(any(target_os = "linux", feature = "soft-key"))]
#[cfg_attr(windows, allow(dead_code))]
mod pin_uv;
#[cfg(any(all(target_os = "linux", test), feature = "soft-key"))]
pub mod soft_key;

#[cfg(target_os = "linux")]
mod hidraw;
#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
pub mod phone;
#[cfg(target_os = "linux")]
pub mod security_key;
#[cfg(windows)]
mod windows;

use filekey_core::{Error, Result};
#[cfg(target_os = "linux")]
pub use linux::{Asking, Window};
#[cfg(windows)]
pub use windows::Asking;
use zeroize::Zeroizing;

/// What a passkey gives FileKey. It's wiped when it's let go.
pub type Key = Zeroizing<[u8; 32]>;

/// Where a passkey is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Via {
    /// Windows Hello, or an app that keeps passkeys.
    ThisComputer,
    Phone,
    SecurityKey,
}

/// A passkey's answer to a sign-in.
pub struct Answer {
    pub credential_id: Vec<u8>,
    pub key: Key,
    /// What it was saved as, when that's told.
    pub name: Option<String>,
    pub via: Via,
}

/// A passkey that was just saved.
pub struct Created {
    pub credential_id: Vec<u8>,
    pub via: Via,
    /// Whether it can give FileKey a key at all. One that can't is no use.
    pub prf: bool,
    /// Its key, where saving it gives that already. Else a sign-in does.
    pub key: Option<Key>,
}

fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0; N];
    getrandom::fill(&mut bytes).map_err(|_| Error::new("random_failed", "The system couldn't make random bytes"))?;
    Ok(bytes)
}
